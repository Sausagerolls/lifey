import Foundation

/// A card the question is about, with the rulings most relevant to the question.
struct CardSource: Identifiable, Hashable, Sendable {
    var id: Int64 { card.id }
    let card: Card
    let rulings: [Ruling]
    let totalRulings: Int
}

/// Optional extra search terms, e.g. suggested by the language model.
struct SearchHints: Sendable {
    var cardNames: [String] = []
    var topics: [String] = []
}

/// Everything found in the local database for one question.
struct RetrievedContext: Sendable {
    /// The question these were found for.
    var question = ""
    var cards: [CardSource] = []
    var glossary: [GlossaryEntry] = []
    var rules: [Rule] = []

    var isEmpty: Bool { cards.isEmpty && glossary.isEmpty && rules.isEmpty }

    /// Reference text for the prompt, at most `budget` characters. Returns the text
    /// and the context trimmed to what actually fit, so the UI shows only real sources.
    func promptText(budget: Int) -> (text: String, used: RetrievedContext) {
        var used = RetrievedContext()
        var parts: [String] = []
        var remaining = budget

        func take(_ block: String) -> Bool {
            guard block.count + 2 <= remaining else { return false }
            parts.append(block)
            remaining -= block.count + 2
            return true
        }

        // Cards: Oracle text always, then as many rulings as fit (card share: 55% of budget).
        let cardBudget = cards.isEmpty ? 0 : Int(Double(budget) * 0.55) / cards.count
        for source in cards {
            var block = "CARD \(source.card.name) (current Oracle text):\n\(source.card.fullText.clipped(900))"
            var keptRulings: [Ruling] = []
            for ruling in source.rulings {
                let line = "\n- Ruling (\(ruling.publishedAt)): \(ruling.comment.clipped(400))"
                if block.count + line.count > max(cardBudget, 600) { break }
                if keptRulings.isEmpty { block += "\nRulings:" }
                block += line
                keptRulings.append(ruling)
            }
            if take(block) {
                used.cards.append(CardSource(card: source.card, rulings: keptRulings, totalRulings: source.totalRulings))
            }
        }

        for entry in glossary {
            if take("GLOSSARY \(entry.term): \(entry.definition.clipped(500))") { used.glossary.append(entry) }
        }

        for rule in rules {
            var text = rule.body.isEmpty ? rule.title : rule.body
            if !rule.examples.isEmpty && text.count < 300 {
                text += " Example: " + rule.examples.clipped(300)
            }
            if take("RULE \(rule.number): \(text.clipped(800))") { used.rules.append(rule) }
        }

        return (parts.joined(separator: "\n\n"), used)
    }
}

extension String {
    func clipped(_ max: Int) -> String {
        count <= max ? self : String(prefix(max - 1)) + "…"
    }
}

/// Finds the cards, glossary entries and rules relevant to a question, using only the local database.
struct Retriever: Sendable {
    let store: ReferenceStore

    /// Very generic glossary terms that match almost every question and crowd out useful entries.
    static let genericTerms: Set<String> = [
        "ability", "card", "player", "spell", "object", "permanent", "turn", "game", "mana", "effect", "damage",
        "creature", "owner", "controller", "control", "you", "opponent", "cast", "play", "text", "type", "name",
        "card type", "source", "source of damage", "life", "draw", "land", "phase", "step", "zone", "color",
        "value", "rules", "rule", "magic", "battlefield", "hand", "library", "graveyard",
    ]

    func retrieve(question: String, hints: SearchHints = SearchHints()) async throws -> RetrievedContext {
        var context = RetrievedContext()
        context.question = question
        let terms = Self.searchTerms(question)

        // Cards
        let index = try await store.cardNameIndex()
        var cardIDs: [Int64] = []
        var cardWords = Set<String>()
        for match in index.matches(in: question) {
            cardIDs.append(contentsOf: match.cardIDs.prefix(1))
            cardWords.formUnion(match.name.split(separator: " ").map(String.init))
        }
        for name in hints.cardNames {
            let n = TextNormalizer.normalize(name)
            if let ids = index.cardIDs(forNormalized: n) {
                cardIDs.append(contentsOf: ids.prefix(1))
                cardWords.formUnion(n.split(separator: " ").map(String.init))
            }
        }
        // Players call cards by their first name: "Kratos" for "Kratos, God of War". Capitalized
        // words that matched nothing are tried as the start of a card name.
        if cardIDs.isEmpty {
            let glossaryTerms = Set(try await store.glossary().map { TextNormalizer.normalize($0.term) })
            for word in Self.possibleNames(in: question) where !glossaryTerms.contains(word) {
                let found = try await store.cards(namePrefix: word, limit: 4)
                if found.count <= 3 { cardIDs.append(contentsOf: found.map(\.id)) }
            }
        }
        var seenCards = Set<Int64>()
        cardIDs = cardIDs.filter { seenCards.insert($0).inserted }
        for card in try await store.cards(ids: Array(cardIDs.prefix(4))) {
            let all = try await store.rulings(for: card.oracleID)
            let ranked = Self.rank(all, by: terms.subtracting(cardWords)) { $0.comment }
            context.cards.append(CardSource(card: card, rulings: ranked, totalRulings: all.count))
        }

        // Glossary: terms that appear in the question, keywords of the cards, and hint topics.
        let glossary = try await store.glossary()
        let normalizedQuestion = " " + TextNormalizer.normalize(question) + " "
        let keywordNames = Set(context.cards.flatMap(\.card.keywords).map { TextNormalizer.normalize($0) })
        let topicNames = Set(hints.topics.map { TextNormalizer.normalize($0) })
        var glossaryHits: [(entry: GlossaryEntry, score: Int)] = []
        for entry in glossary {
            let term = TextNormalizer.normalize(entry.term)
            guard !term.isEmpty, !Self.genericTerms.contains(term) else { continue }
            var score = 0
            if keywordNames.contains(term) { score = 2 }
            if topicNames.contains(term) { score = max(score, 2) }
            let variants = [term, term + "s", term + "es", term + "ed", term + "ing", term + "d"]
            if variants.contains(where: { normalizedQuestion.contains(" \($0) ") }) { score = 3 }
            if score > 0 {
                // Keyword abilities and actions are what most questions hinge on; after that,
                // longer and more specific terms win ties ("first strike" over "strike").
                let keywordBonus = entry.definition.localizedCaseInsensitiveContains("keyword") ? 50 : 0
                glossaryHits.append((entry, score * 100 + keywordBonus + term.count))
            }
        }
        glossaryHits.sort { $0.score > $1.score }
        context.glossary = glossaryHits.prefix(5).map(\.entry)

        // Rules
        var rules: [Rule] = []
        var seenRules = Set<String>()
        func add(_ list: [Rule]) {
            for r in list where seenRules.insert(r.number).inserted { rules.append(r) }
        }

        // a. Rule numbers written in the question.
        for number in question.referencedRuleNumbers.prefix(4) {
            add(Self.best(try await store.ruleTree(number), terms: terms, keep: 6))
        }

        // b. Rules the glossary entries point to ("See rule 702.19").
        for entry in context.glossary {
            // The first reference is the defining rule; later ones are usually variants.
            for number in entry.definition.referencedRuleNumbers.prefix(1) {
                add(Self.best(try await store.ruleTree(number), terms: terms, keep: 4))
            }
        }

        // c. Full-text search with the question's own words and hint topics.
        let ftsTerms = terms.subtracting(cardWords).sorted()
        let topicPhrases = hints.topics.map { TextNormalizer.normalize($0) }.filter { !$0.isEmpty }
        if let query = Self.ftsQuery(words: ftsTerms, phrases: topicPhrases) {
            add(try await store.searchRules(fts: query, limit: 8))
        }

        context.rules = rules
        return context
    }

    // MARK: Helpers

    /// Capitalized words that are not ordinary sentence words: likely the start of a card name.
    static func possibleNames(in question: String) -> [String] {
        TextNormalizer.words(question)
            .filter { $0.original.first?.isUppercase == true && $0.normalized.count >= 4 }
            .map(\.normalized)
            .filter { !TextNormalizer.stopwords.contains($0) && !TextNormalizer.commonWordCardNames.contains($0)
                && !["does", "what", "when", "where", "which", "while", "with", "card", "cards", "rules", "ruling", "rulings", "tell", "show", "explain", "magic"].contains($0) }
    }

    /// Meaningful words of the question, lightly stemmed, for ranking.
    static func searchTerms(_ text: String) -> Set<String> {
        Set(TextNormalizer.words(text).map(\.normalized)
            .map { $0.hasSuffix("'s") ? String($0.dropLast(2)) : $0 }
            .filter { $0.count > 2 && !TextNormalizer.stopwords.contains($0) && Int($0) == nil })
    }

    static func stem(_ w: String) -> String {
        for suffix in ["ing", "ed", "es", "s"] where w.count > suffix.count + 3 && w.hasSuffix(suffix) {
            return String(w.dropLast(suffix.count))
        }
        return w
    }

    /// Items ordered by how many of `terms` they contain; ties keep their original order.
    static func rank<T>(_ items: [T], by terms: Set<String>, text: (T) -> String) -> [T] {
        let stems = Set(terms.map(stem))
        guard !stems.isEmpty else { return items }
        return items.enumerated().map { (offset, item) -> (Int, Int, T) in
            let words = Set(TextNormalizer.words(text(item)).map { stem($0.normalized) })
            return (stems.intersection(words).count, offset, item)
        }
        .sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }
        .map(\.2)
    }

    /// The head of a rule tree plus the `keep` entries that best match the question, in document order.
    static func best(_ tree: [Rule], terms: Set<String>, keep: Int) -> [Rule] {
        guard let head = tree.first else { return [] }
        let rest = Array(tree.dropFirst())
        let top = Set(rank(rest, by: terms) { $0.body + " " + $0.title }.prefix(keep).map(\.number))
        return [head] + rest.filter { top.contains($0.number) }
    }

    /// An FTS5 OR-query. Every word is quoted so user text can never break the query syntax.
    static func ftsQuery(words: [String], phrases: [String]) -> String? {
        func quote(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "") + "\"" }
        let items = phrases.map(quote) + words.map(quote)
        return items.isEmpty ? nil : items.joined(separator: " OR ")
    }
}
