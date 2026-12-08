import Foundation
#if canImport(UIKit)
import UIKit
#endif

// The on-device model is small and will happily invent rules, rule numbers and card text.
// Everything in this file exists to stop that reaching the player:
//
// 1. The model never writes card text or rule text. Those are always shown verbatim from the
//    database (`SourceItem`), and the model only writes a short answer and reasons.
// 2. Questions that are really lookups ("what does Rhystic Study do", "what is trample") are
//    answered straight from the database with no model at all (`DirectLookup`).
// 3. Each reason the model gives must name one numbered source, and the decoder can only pick
//    from the sources it was actually shown (see `RulesAssistant`).
// 4. After generation, `Verifier` checks every sentence against the sources: rule numbers,
//    card names and quotes must exist in them, and most of the words must be supported by
//    the cited text. Anything that fails is dropped; if the answer itself fails, the player
//    gets the relevant rules verbatim instead of an answer.

/// One piece of reference text shown to the model and, verbatim, to the player.
struct SourceItem: Identifiable, Equatable, Sendable {
    enum Kind: Sendable { case card, ruling, glossary, rule }

    /// "S1", "S2"… Stable within one answer; the model cites sources by this id.
    let id: String
    let kind: Kind
    /// "Lightning Bolt", "Ruling on Lightning Bolt", "Trample", "702.19c"
    let title: String
    /// Exact text from the database.
    let body: String
    /// Set for rules: the rule number, e.g. "702.19c".
    var ruleNumber: String? = nil
    /// Set for cards and rulings: the card it belongs to.
    var cardName: String? = nil

    var label: String {
        switch kind {
        case .card: "Card · \(title)"
        case .ruling: "Ruling · \(cardName ?? "")"
        case .glossary: "Glossary · \(title)"
        case .rule: "Rule \(title)"
        }
    }

    /// How the source is written into the prompt.
    func promptLine(clip: Int) -> String {
        switch kind {
        case .card: "[\(id)] CARD \(title), current official Oracle text:\n\(body.clipped(clip))"
        case .ruling: "[\(id)] OFFICIAL RULING on \(cardName ?? title): \(body.clipped(clip))"
        case .glossary: "[\(id)] GLOSSARY \(title): \(body.clipped(clip))"
        case .rule: "[\(id)] RULE \(title):\n\(body.clipped(max(clip, 1_600)))"
        }
    }
}

/// The numbered sources for one question, cut to what fits the model's budget.
struct SourceSet: Sendable {
    var items: [SourceItem] = []

    var isEmpty: Bool { items.isEmpty }
    var ids: [String] { items.map(\.id) }
    func item(_ id: String) -> SourceItem? { items.first { $0.id == id } }

    static let clip = 900

    var promptText: String {
        items.map { $0.promptLine(clip: Self.clip) }.joined(separator: "\n\n")
    }

    /// Cards first (with at most three rulings each), then glossary entries, then rules,
    /// until `budget` characters of prompt text are used. Fewer, better sources keep a
    /// small model on track; a long prompt is where it starts to drift.
    init(_ context: RetrievedContext, budget: Int, maxItems: Int = 14) {
        var all: [SourceItem] = []
        func next() -> String { "S\(all.count + 1)" }
        var used = 0
        func add(_ make: (String) -> SourceItem) -> Bool {
            guard all.count < maxItems else { return false }
            let item = make(next())
            let cost = item.promptLine(clip: Self.clip).count + 2
            guard used + cost <= budget else { return false }
            all.append(item)
            used += cost
            return true
        }

        for source in context.cards {
            let card = source.card
            guard add({ SourceItem(id: $0, kind: .card, title: card.name, body: card.fullText, cardName: card.name) }) else { continue }
            for ruling in source.rulings.prefix(3) {
                _ = add { SourceItem(id: $0, kind: .ruling, title: "Ruling on \(card.name)", body: ruling.comment, cardName: card.name) }
            }
        }
        // A glossary entry is a vague one-liner ("See rule 702.2"). When its rules are here, they
        // say the same thing properly, and a small model explains from the vague one if it can.
        let ruleNumbers = Set(context.rules.map(\.number))
        for entry in context.glossary.prefix(3) {
            if let n = entry.definition.referencedRuleNumbers.first,
               ruleNumbers.contains(where: { $0.hasPrefix(n) && $0 != n }) { continue }
            _ = add { SourceItem(id: $0, kind: .glossary, title: entry.term, body: entry.definition) }
        }
        // Subrules are grouped under their rule ("702.2 Deathtouch": 702.2b, 702.2c…), so a keyword
        // is one source the model can explain from, not five fragments it picks the first of.
        // Filler such as "Deathtouch is a static ability." or "…are redundant." is left out.
        let headings = Dictionary(context.rules.map { ($0.number, $0) }, uniquingKeysWith: { a, _ in a })
        var groups: [(key: String, rules: [Rule])] = []
        for rule in context.rules where !rule.body.isEmpty && !Self.isFiller(rule.body) {
            let key = rule.isSubrule ? rule.parent : rule.number
            if let i = groups.firstIndex(where: { $0.key == key }) { groups[i].rules.append(rule) }
            else { groups.append((key, [rule])) }
        }
        // Rules for the things the question names come first; a small model leans on what it reads first.
        let question = " " + TextNormalizer.normalize(context.question) + " "
        func named(_ key: String) -> Bool {
            guard let title = headings[key]?.title, !title.isEmpty else { return false }
            return question.contains(" " + TextNormalizer.normalize(title) + " ")
        }
        // Full-text matches on common words ("stop", "work") drag in unrelated rules: keep only a few.
        let namedGroups = groups.filter { named($0.key) }
        groups = namedGroups + groups.filter { !named($0.key) }.prefix(namedGroups.count >= 2 ? 1 : 3)

        // When a question pairs keywords ("deathtouch with trample"), the subrules that share words
        // with the other keyword's rules are the ones that connect them (702.2c talks about the
        // "excess damage" that 702.19b assigns). Put those first.
        if namedGroups.count >= 2 {
            let groupWords = namedGroups.map { g in Verifier.stems(g.rules.map(\.body).joined(separator: " ")) }
            for (i, group) in groups.enumerated() where named(group.key) {
                guard let own = namedGroups.firstIndex(where: { $0.key == group.key }) else { continue }
                var others = Verifier.stems(context.question)
                for (j, words) in groupWords.enumerated() where j != own { others.formUnion(words) }
                groups[i].rules = group.rules
                    .map { ($0, Verifier.stems($0.body).intersection(others).count) }
                    .sorted { $0.1 > $1.1 }
                    .prefix(3)
                    .map(\.0)
            }
        }

        for group in groups {
            let cap = named(group.key) ? 1_600 : 700
            let title = headings[group.key].map { $0.title.isEmpty ? group.key : "\(group.key) \($0.title)" } ?? group.key
            var body = ""
            for rule in group.rules {
                var text = rule.number + " " + rule.body
                if !rule.examples.isEmpty && rule.body.count < 300 { text += "\nExample: " + rule.examples }
                // Each subrule goes in whole or not at all, so nothing is cut mid-sentence.
                if body.count + text.count > cap && !body.isEmpty { continue }
                body += (body.isEmpty ? "" : "\n") + text
            }
            _ = add { SourceItem(id: $0, kind: .rule, title: title, body: body, ruleNumber: group.key) }
        }
        items = all
    }

    init(items: [SourceItem]) { self.items = items }

    static func isFiller(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasSuffix("are redundant.") || t.wholeMatch(of: /.{0,40} is a (static|triggered|activated) ability\./) != nil
    }

    /// The most useful few sources to show when there is no checked answer.
    func top(_ n: Int) -> [SourceItem] {
        let cards = items.filter { $0.kind == .card }
        let rest = items.filter { $0.kind != .card && $0.kind != .ruling }
        return Array((cards + rest).prefix(n))
    }
}

// MARK: - Results

struct VerifiedReason: Equatable, Sendable {
    let point: String
    let sourceID: String
    /// Set when this explains a keyword or game term from the question, e.g. "Deathtouch".
    var term: String? = nil
}

/// What the player is shown for one question.
enum GroundedResult: Sendable {
    /// Answered from the database with no model: the text is a fixed sentence.
    case direct(text: String, sources: [SourceItem])
    /// A model answer that passed every check, with the explanations and reasons that survived.
    case verified(answer: String, concepts: [VerifiedReason], reasons: [VerifiedReason], sources: [SourceItem])
    /// No answer could be checked. Shows the most relevant rules verbatim instead.
    case unverified(note: String, sources: [SourceItem])
}

// MARK: - Direct lookups

/// Questions that are really "show me this card" or "what is this keyword" never go to the model.
enum DirectLookup {
    private static let leads = [
        "what does ", "what do ", "what is ", "what's ", "whats ", "what are ", "how does ", "how do ",
        "tell me about ", "explain ", "define ", "show me ", "read me ", "read out ", "read ", "look up ",
        "oracle text for ", "oracle text of ", "card text for ", "card text of ", "what is the text of ",
        "the text of ", "text of ", "meaning of ", "the card rules for ", "card rules for ", "the rules for ",
        "rules for ", "the rules on ", "rules on ", "the rulings for ", "rulings for ", "the rulings on ", "rulings on ",
        "rulings about ", "rules about ", "the card ", "card ", "about ", "on ", "for ", "the ", "a ", "an ",
    ]
    private static let tails = [
        " do", " does", " work", " works", " say", " says", " mean", " means", " card", " text",
        " ability", " keyword", " oracle text", " rules", " rule", " exactly", " again", " please", " say exactly",
    ]

    /// The thing being asked about, if the whole question is just a name wrapped in a lookup phrase.
    static func subject(of question: String) -> String? {
        var q = question.lowercased()
            .replacingOccurrences(of: "[[", with: "").replacingOccurrences(of: "]]", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        var changed = true
        var leadFound = false
        while changed {
            changed = false
            for lead in leads where q.hasPrefix(lead) {
                q.removeFirst(lead.count)
                changed = true
                leadFound = true
            }
            for tail in tails where q.hasSuffix(tail) {
                q.removeLast(tail.count)
                changed = true
            }
            q = q.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
        }
        // "trample" on its own is a lookup; a long sentence with no lookup phrase is not.
        let n = TextNormalizer.normalize(q)
        guard !n.isEmpty, leadFound || n.split(separator: " ").count <= 5 else { return nil }
        return n
    }

    static func answer(_ question: String, context: RetrievedContext) -> GroundedResult? {
        guard let subject = subject(of: question) else { return nil }

        // A keyword or game term first: "storm" is both a keyword and a card from the glossary, with the rule that defines it.
        for entry in context.glossary where TextNormalizer.normalize(entry.term) == subject {
            var items: [SourceItem] = [SourceItem(id: "S1", kind: .glossary, title: entry.term, body: entry.definition)]
            if let number = entry.definition.referencedRuleNumbers.first {
                let tree = context.rules.filter { $0.number == number || $0.parent == number }
                for rule in tree.prefix(4) {
                    let text = rule.body.isEmpty ? rule.title : rule.body
                    items.append(SourceItem(id: "S\(items.count + 1)", kind: .rule, title: rule.number,
                                            body: text, ruleNumber: rule.number))
                }
            }
            return .direct(text: "This is the official definition of \(entry.term) from the Comprehensive Rules.", sources: items)
        }
        // A card, by full name, by one face of a double-faced card, or by the part before the
        // comma ("Kratos" for "Kratos, God of War"). Several cards can share a first name.
        let wantsRulings = question.lowercased().contains("ruling")
        let matching = context.cards.filter { source in
            let name = source.card.name
            let names = [name] + name.components(separatedBy: " // ") + [String(name.split(separator: ",").first ?? "")]
            return names.contains { TextNormalizer.normalize($0) == subject }
        }
        if !matching.isEmpty {
            var items: [SourceItem] = []
            for source in matching {
                let card = source.card
                items.append(SourceItem(id: "S\(items.count + 1)", kind: .card, title: card.name, body: card.fullText, cardName: card.name))
                for ruling in source.rulings.prefix(wantsRulings ? 8 : 3) {
                    items.append(SourceItem(id: "S\(items.count + 1)", kind: .ruling, title: "Ruling on \(card.name)",
                                            body: ruling.comment, cardName: card.name))
                }
            }
            if matching.count > 1 {
                let list = matching.map(\.card.name).joined(separator: " and ")
                return .direct(text: "There are \(matching.count) cards with that name: \(list). This is their current official Oracle text.", sources: items)
            }
            let source = matching[0]
            let shownRulings = min(source.rulings.count, wantsRulings ? 8 : 3)
            let more = source.totalRulings == 0 ? " It has no official rulings."
                : source.totalRulings > shownRulings ? " It has \(source.totalRulings) official rulings; the most relevant are below." : ""
            return .direct(text: "This is the current official Oracle text for \(source.card.name).\(more)", sources: items)
        }

        // A lookup for a name that is not in the database: say so rather than let the model guess.
        if context.cards.isEmpty, !Retriever.possibleNames(in: question).isEmpty,
           Retriever.possibleNames(in: question).allSatisfy({ subject.contains($0) }) {
            return .unverified(note: "I couldn't find a card called \"\(subject.capitalized)\" in the card data on this phone. Check the spelling, or update the rules data from the menu if it's a new card.", sources: [])
        }

        return nil
    }
}

// MARK: - Checking the model's answer

/// What the model produced, before checking.
struct DraftAnswer: Sendable {
    var concepts: [(term: String, sourceID: String, point: String)] = []
    var reasons: [(sourceID: String, point: String)]
    var settled: Bool
    var answer: String
}

enum Verifier {
    struct Outcome: Sendable {
        var answer: String?
        var concepts: [VerifiedReason] = []
        var reasons: [VerifiedReason]
        /// Why things were dropped. Not shown to players; useful when tuning.
        var notes: [String]
    }

    /// Words a correct explanation uses that will not appear in the rules text itself.
    static let connectives: Set<String> = [
        "because", "since", "therefore", "instead", "even", "must", "may", "both", "every", "each", "also",
        "still", "only", "however", "although", "though", "unless", "rather", "yes", "answer", "which",
        "whether", "then", "than", "first", "after", "before", "once", "does", "apply", "applies", "work",
        "works", "happen", "happens", "result", "results", "get", "gets", "need", "needs", "case", "source",
        "sources", "rule", "rules", "ruling", "rulings", "card", "cards", "oracle", "text", "says", "say", "said",
        "player", "players", "you", "your", "it", "its", "can", "can't", "cannot", "not", "this", "that", "there",
        "here", "would", "could", "should", "will", "won't", "isn't", "doesn't", "don't", "aren't", "wasn't",
        "means", "mean", "meaning", "like", "same", "different", "other", "another", "own", "way", "time",
        "times", "any", "all", "some", "none", "more", "less", "many", "much", "number", "amount", "able",
        "allowed", "allow", "allows", "counts", "count", "treated", "treat", "considered", "normally", "usually",
        "always", "never", "anything", "something", "nothing", "while", "during", "until", "into", "onto",
        // Plain table talk for things the rules say more formally.
        "kill", "kills", "killed", "die", "dies", "dead", "enough", "rest", "remaining", "remainder", "extra",
        "leftover", "left", "over", "just", "single", "one", "two", "three", "four", "five", "point", "points",
        "goes", "go", "going", "through", "past", "normal", "special", "example", "say", "suppose", "means",
        "assign", "assigns", "assigned", "deal", "deals", "dealt", "how", "much", "together", "combined",
        "combine", "combines", "interact", "interacts", "interaction", "effect", "effects", "keyword", "ability",
        "abilities", "creature", "creatures", "attacker", "attacking", "blocker", "blocking", "blocked",
        "defending", "opponent", "player's", "toughness", "power", "damage", "lethal", "excess", "excessive",
        "choose", "chooses", "choice", "choices", "decide", "decides", "distribute", "distributes", "split",
        "splits", "divide", "divides", "make", "makes", "process", "according", "remain", "result", "matter",
        "matters", "important", "work", "together", "both", "either", "neither", "instead", "rather",
    ]

    static func verify(_ draft: DraftAnswer, sources: SourceSet, question: String, names: CardNameIndex) -> Outcome {
        var notes: [String] = []
        let allText = sources.items.map { $0.title + " " + $0.body + " " + ($0.cardName ?? "") }.joined(separator: "\n")
        let questionWords = stems(question)
        let allWords = stems(allText).union(questionWords)

        // Rule numbers and card names anything may mention: those in the sources and the question.
        var allowedRules = Set<String>(sources.items.compactMap { $0.ruleNumber })
        allowedRules.formUnion(allText.referencedRuleNumbers)
        allowedRules.formUnion(question.referencedRuleNumbers)
        var allowedCards = Set<String>(names.matches(in: allText).map { $0.name })
        allowedCards.formUnion(names.matches(in: question).map { $0.name })
        allowedCards.formUnion(sources.items.compactMap { $0.cardName }.map { TextNormalizer.normalize($0) })

        func problems(_ text: String, support: Set<String>, threshold: Double) -> String? {
            for n in text.referencedRuleNumbers where !allowedRules.contains(where: { $0.hasPrefix(n) || n.hasPrefix($0) }) {
                return "mentions rule \(n), which is not in the sources"
            }
            for match in names.matches(in: text) where !allowedCards.contains(match.name) && !isPlainWord(match.name) {
                return "mentions the card \(match.name), which is not in the sources"
            }
            for quote in quotes(in: text) {
                let q = TextNormalizer.normalize(quote)
                if q.split(separator: " ").count >= 3 && !TextNormalizer.normalize(allText).contains(q) {
                    return "quotes text that is not in the sources: \(quote)"
                }
            }
            let words = stems(text).subtracting(connectiveStems)
            guard !words.isEmpty else { return nil }
            let supported = words.filter { w in support.contains(w) || support.contains { $0.count >= 5 && w.count >= 5 && $0.prefix(5) == w.prefix(5) } }
            let share = Double(supported.count) / Double(words.count)
            if share < threshold {
                let missing = words.subtracting(supported).sorted().joined(separator: ", ")
                return "too many words not found in the sources (\(Int(share * 100))%): \(missing)"
            }
            return nil
        }

        var seenPoints = Set<String>()
        var concepts: [VerifiedReason] = []
        for concept in draft.concepts {
            let point = concept.point.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !point.isEmpty, seenPoints.insert(TextNormalizer.normalize(point)).inserted else { continue }
            guard let source = sources.item(concept.sourceID) else { continue }
            // A term's own glossary entry also counts as support for explaining it.
            let glossary = sources.items.filter { $0.kind == .glossary && TextNormalizer.normalize($0.title) == TextNormalizer.normalize(concept.term) }
            let supportText = ([source] + glossary).map { $0.title + " " + $0.body }.joined(separator: " ")
            let support = stems(supportText).union(questionWords)
            if let problem = problems(point, support: support, threshold: 0.5) {
                notes.append("dropped explanation of \(concept.term) [\(source.id)]: \(problem)")
                continue
            }
            concepts.append(VerifiedReason(point: point, sourceID: source.id, term: concept.term))
        }

        var reasons: [VerifiedReason] = []
        for reason in draft.reasons {
            let point = reason.point.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !point.isEmpty, seenPoints.insert(TextNormalizer.normalize(point)).inserted else { continue }
            guard let source = sources.item(reason.sourceID) else {
                notes.append("dropped reason citing unknown \(reason.sourceID)")
                continue
            }
            let support = stems(source.title + " " + source.body + " " + (source.cardName ?? "")).union(questionWords)
            if let problem = problems(point, support: support, threshold: 0.5) {
                notes.append("dropped reason [\(source.id)]: \(problem)")
                continue
            }
            reasons.append(VerifiedReason(point: point, sourceID: source.id))
        }

        var answer: String? = draft.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !draft.settled {
            notes.append("model said the sources do not settle it")
            answer = nil
        } else if answer?.isEmpty != false {
            answer = nil
        } else if let problem = problems(answer!, support: allWords, threshold: 0.55) {
            notes.append("dropped answer: \(problem)")
            answer = nil
        } else if reasons.isEmpty && concepts.isEmpty {
            notes.append("dropped answer: no reason survived checking")
            answer = nil
        }
        // Checked points are kept even when the answer is not: they can still be shown on their own.
        return Outcome(answer: answer, concepts: concepts, reasons: reasons, notes: notes)
    }

    /// A one-word card name that is also an ordinary English word ("Excess", "Opt") is far more
    /// likely to be the word than the card.
    static func isPlainWord(_ name: String) -> Bool {
        guard !name.contains(" ") else { return false }
        #if canImport(UIKit)
        let checker = UITextChecker()
        let range = NSRange(location: 0, length: (name as NSString).length)
        return checker.rangeOfMisspelledWord(in: name, range: range, startingAt: 0, wrap: false, language: "en").location == NSNotFound
        #else
        return false
        #endif
    }

    private static let connectiveStems = Set(connectives.map { Retriever.stem(TextNormalizer.normalize($0)) })

    /// Meaningful words, stemmed, ignoring stopwords and numbers.
    static func stems(_ text: String) -> Set<String> {
        Set(TextNormalizer.words(text).map(\.normalized)
            .map { $0.hasSuffix("'s") ? String($0.dropLast(2)) : $0 }
            .filter { $0.count > 2 && !TextNormalizer.stopwords.contains($0) && Int($0) == nil }
            .map(Retriever.stem))
    }

    static func quotes(in text: String) -> [String] {
        text.matches(of: /["“]([^"”]{6,})["”]/).map { String($0.output.1) }
    }
}
