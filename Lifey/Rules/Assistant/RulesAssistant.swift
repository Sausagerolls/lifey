import Foundation
import FoundationModels

/// Whether Apple's on-device model can answer right now. Lifey runs on iOS 17, but the
/// model needs iOS 26 and Apple Intelligence; without it the chat still shows the closest rules.
enum AssistantAvailability: Equatable, Sendable {
    case available
    case unavailable(String)

    static var current: AssistantAvailability {
        guard #available(iOS 26.0, *) else {
            return .unavailable("Answers need iOS 26 with Apple Intelligence. Lifey will show the closest matching rules instead.")
        }
        return RulesAssistant.availability
    }

    var isAvailable: Bool { self == .available }
}

/// Search terms the model pulls out of a question before retrieval.
@available(iOS 26.0, *)
@Generable
struct SearchPlan {
    @Guide(description: "Exact names of Magic: The Gathering cards mentioned in the question. Empty if none.")
    var cardNames: [String]

    @Guide(description: "Two to five short Magic rules terms to look up, such as 'trample', 'state-based actions', 'the stack', 'replacement effect', 'commander tax'.")
    var topics: [String]
}

/// Answers one rules question at a time with Apple's on-device language model, grounded in
/// the local database. See Grounding.swift for how answers are kept to what the sources say.
/// Each question gets a fresh session: no chat history, so the small context window is spent
/// on reference material instead of conversation.
@available(iOS 26.0, *)
struct RulesAssistant: Sendable {
    let retriever: Retriever

    static var availability: AssistantAvailability {
        switch SystemLanguageModel.default.availability {
        case .available:
            return .available
        case .unavailable(.deviceNotEligible):
            return .unavailable("This device does not support Apple Intelligence. Lifey will show the closest matching rules instead.")
        case .unavailable(.appleIntelligenceNotEnabled):
            return .unavailable("Turn on Apple Intelligence in Settings to get answers. Until then Lifey shows the closest matching rules.")
        case .unavailable(.modelNotReady):
            return .unavailable("The on-device model is still downloading. Try again in a few minutes.")
        case .unavailable:
            return .unavailable("The on-device model is not available right now.")
        }
    }

    static let instructions = """
        You help players with Magic: The Gathering rules questions during a game.
        You may ONLY use the numbered SOURCES in the prompt. They are exact text from the \
        Comprehensive Rules, official card Oracle text and official rulings. You know nothing else about Magic.
        Rules for your reply:
        - For each keyword or game term listed in the schema, explain what it does in plain words, from its source.
        - Each reason states one fact from the single source it cites, in plain words. Add nothing the source does not say.
        - Explain how the facts combine to answer the question, the way a friendly judge would.
        - Never describe what a card does except by restating its CARD source. Never mention a card, ability \
        or rule number that is not in the sources.
        - Set settled to "no" if the sources do not clearly answer the question. Do not guess.
        - The answer is at most three short sentences. Start with the practical result for the player \
        (for example how much damage goes where, or whether something happens). Add a short example if it helps. \
        Use only the facts in your explanations and reasons.
        - Explain keywords from the numbered RULE sources, not from GLOSSARY one-liners. Say what the \
        keyword actually does in play; never just that it is a static ability.
        """

    enum Event: Sendable {
        case searching
        case writing
    }

    /// Characters of source text in the prompt. The model's context is about 4,000 tokens; a
    /// tighter prompt with only the best sources gives it far less room to drift.
    static let sourceBudget = 5_000

    /// Runs retrieval, the direct lookup, generation and checking.
    func answer(_ question: String, onEvent: @Sendable (Event) async -> Void) async throws -> GroundedResult {
        await onEvent(.searching)
        let hints = (try? await plan(question)) ?? SearchHints()
        let context = try await retriever.retrieve(question: question, hints: hints)

        if let direct = DirectLookup.answer(question, context: context) { return direct }

        var sources = SourceSet(context, budget: Self.sourceBudget)
        guard !sources.isEmpty else {
            return .unverified(note: "Nothing in the rules on this phone matched that question. Try naming the card or the keyword.", sources: [])
        }

        await onEvent(.writing)
        let names = try await retriever.store.cardNameIndex()
        for attempt in 0..<3 {
            do {
                let terms = Self.terms(in: question, context: context)
                let draft = try await generate(question, sources: sources, terms: terms)
                var outcome = Verifier.verify(draft, sources: sources, question: question, names: names)
                await factCheck(&outcome, sources: sources, question: question)
                #if DEBUG
                RulesCheckLog.write(question: question, draft: draft, notes: outcome.notes)
                #endif
                let cited = Set((outcome.concepts + outcome.reasons).map(\.sourceID))
                let shown = sources.items.filter { cited.contains($0.id) || $0.kind == .card }
                guard let answer = outcome.answer else {
                    if outcome.concepts.isEmpty && outcome.reasons.isEmpty {
                        return .unverified(
                            note: "I couldn't find an answer I could check against the rules. This is what they say:",
                            sources: sources.top(5))
                    }
                    return .verified(
                        answer: "I couldn't confirm a short answer, but each point below is checked against the rules.",
                        concepts: outcome.concepts, reasons: outcome.reasons, sources: shown)
                }
                return .verified(answer: answer, concepts: outcome.concepts, reasons: outcome.reasons, sources: shown)
            } catch LanguageModelSession.GenerationError.exceededContextWindowSize where attempt < 2 {
                sources = SourceSet(context, budget: Self.sourceBudget * (attempt == 0 ? 6 : 4) / 10)
            }
        }
        throw LanguageModelSession.GenerationError.exceededContextWindowSize(.init(debugDescription: "Reference material too long"))
    }

    /// The answer, generated against a schema built for this question: each reason's source
    /// can only be one of the ids actually in the prompt.
    /// Keywords and game terms the question names, which the answer should explain.
    static func terms(in question: String, context: RetrievedContext) -> [String] {
        let q = " " + TextNormalizer.normalize(question) + " "
        return context.glossary
            .filter { entry in
                let t = TextNormalizer.normalize(entry.term)
                return !t.isEmpty && [t, t + "s", t + "es"].contains { q.contains(" \($0) ") }
            }
            .map(\.term)
            .prefix(3)
            .map { $0 }
    }

    private func generate(_ question: String, sources: SourceSet, terms: [String]) async throws -> DraftAnswer {
        let reason = DynamicGenerationSchema(name: "Reason", properties: [
            .init(name: "source", description: "The id of the one source this fact comes from.",
                  schema: DynamicGenerationSchema(name: "SourceID", anyOf: sources.ids)),
            .init(name: "fact", description: "One fact from that source that matters for the question, in plain words.",
                  schema: DynamicGenerationSchema(type: String.self)),
        ])
        var properties: [DynamicGenerationSchema.Property] = []
        var dependencies = [reason]
        if !terms.isEmpty {
            let concept = DynamicGenerationSchema(name: "Concept", properties: [
                .init(name: "term", schema: DynamicGenerationSchema(name: "Term", anyOf: terms)),
                .init(name: "source", description: "The id of the source that defines this term.",
                      schema: DynamicGenerationSchema(name: "ConceptSourceID", anyOf: sources.ids)),
                .init(name: "meaning", description: "What this term does, in one or two plain sentences taken from that source.",
                      schema: DynamicGenerationSchema(type: String.self)),
            ])
            dependencies.append(concept)
            properties.append(.init(
                name: "explanations", description: "One explanation for each of these terms: \(terms.joined(separator: ", ")).",
                schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(referenceTo: "Concept"),
                                                minimumElements: terms.count, maximumElements: terms.count)))
        }
        let root = DynamicGenerationSchema(name: "RulesAnswer", properties: properties + [
            .init(name: "reasons", description: "One to four facts from the sources that together answer the question, each citing its source.",
                  schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(referenceTo: "Reason"),
                                                  minimumElements: 1, maximumElements: 4)),
            .init(name: "settled", description: "yes only if the sources clearly answer the question.",
                  schema: DynamicGenerationSchema(name: "Settled", anyOf: ["yes", "no"])),
            .init(name: "answer", description: "At most three short sentences: the practical result first, then a short example if it helps.",
                  schema: DynamicGenerationSchema(type: String.self)),
        ])
        let schema = try GenerationSchema(root: root, dependencies: dependencies)

        let session = LanguageModelSession(
            model: SystemLanguageModel(guardrails: .permissiveContentTransformations),
            instructions: Self.instructions)
        let prompt = """
            SOURCES:
            \(sources.promptText)

            QUESTION: \(question)
            """
        let response = try await session.respond(
            to: prompt, schema: schema,
            options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 700))
        let content = response.content

        let concepts: [(String, String, String)] = ((try? content.value([GeneratedContent].self, forProperty: "explanations")) ?? [])
            .compactMap { item in
                guard let term = try? item.value(String.self, forProperty: "term"),
                      let id = try? item.value(String.self, forProperty: "source"),
                      let meaning = try? item.value(String.self, forProperty: "meaning") else { return nil }
                return (term, id, meaning)
            }

        let reasons: [(String, String)] = ((try? content.value([GeneratedContent].self, forProperty: "reasons")) ?? [])
            .compactMap { item in
                guard let id = try? item.value(String.self, forProperty: "source"),
                      let fact = try? item.value(String.self, forProperty: "fact") else { return nil }
                return (id, fact)
            }
        return DraftAnswer(
            concepts: concepts.map { (term: $0.0, sourceID: $0.1, point: $0.2) },
            reasons: reasons.map { (sourceID: $0.0, point: $0.1) },
            settled: (try? content.value(String.self, forProperty: "settled")) == "yes",
            answer: (try? content.value(String.self, forProperty: "answer")) ?? "")
    }

    /// Word checks cannot see a flipped meaning ("deathtouch stops trample" uses only words the
    /// rules use). So every statement that survived them is put to the model again, on its own,
    /// beside only the source it cites, as a yes/no question. Anything not supported is dropped,
    /// and an unsupported answer means no answer.
    private func factCheck(_ outcome: inout Verifier.Outcome, sources: SourceSet, question: String) async {
        func supported(_ statement: String, by items: [SourceItem], answering question: String? = nil) async -> Bool {
            let schema = DynamicGenerationSchema(name: "Verdict", properties: [
                .init(name: "verdict", schema: DynamicGenerationSchema(name: "Support", anyOf: ["supported", "not supported"])),
            ])
            guard let generation = try? GenerationSchema(root: schema, dependencies: []) else { return false }
            let session = LanguageModelSession(
                model: SystemLanguageModel(guardrails: .permissiveContentTransformations),
                instructions: """
                    You check statements about Magic: The Gathering rules against official text. \
                    Answer "supported" only if the official text says the statement is true, or it follows \
                    directly from the text. Answer "not supported" if the statement contradicts the text, \
                    adds something the text does not say, or gets a detail wrong.
                    """)
            let text = items.map { "\($0.label): \($0.body)" }.joined(separator: "\n\n")
            var prompt = "OFFICIAL TEXT:\n\(text)\n\nSTATEMENT: \(statement)"
            if let question {
                prompt = "OFFICIAL TEXT:\n\(text)\n\nQUESTION: \(question)\n\nANSWER: \(statement)\n\n" +
                    "Is the ANSWER about what the QUESTION asks, and does every part of it follow from the OFFICIAL TEXT? " +
                    "If it talks about something the question did not ask, it is not supported."
            }
            guard let response = try? await session.respond(
                to: prompt, schema: generation,
                options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 20)) else { return false }
            return (try? response.content.value(String.self, forProperty: "verdict")) == "supported"
        }

        var kept: [VerifiedReason] = []
        for item in outcome.concepts {
            guard let source = sources.item(item.sourceID) else { continue }
            if await supported("\(item.term ?? ""): \(item.point)", by: [source]) { kept.append(item) }
            else { outcome.notes.append("fact check dropped explanation of \(item.term ?? ""): \(item.point)") }
        }
        outcome.concepts = kept

        kept = []
        for item in outcome.reasons {
            guard let source = sources.item(item.sourceID) else { continue }
            if await supported(item.point, by: [source]) { kept.append(item) }
            else { outcome.notes.append("fact check dropped reason: \(item.point)") }
        }
        outcome.reasons = kept

        // The answer is checked against everything its surviving explanations and reasons cite.
        guard let answer = outcome.answer else { return }
        let cited = Set((outcome.concepts + outcome.reasons).map(\.sourceID))
        let basis = sources.items.filter { cited.contains($0.id) }
        let answerHolds = basis.isEmpty ? false : await supported(answer, by: basis, answering: question)
        if !answerHolds {
            outcome.notes.append("fact check dropped answer: \(answer)")
            outcome.answer = nil
        }
    }

    /// One short guided-generation call that turns free text into search terms. Card names it
    /// suggests are only used if they exist in the database.
    private func plan(_ question: String) async throws -> SearchHints {
        let session = LanguageModelSession(
            instructions: "Extract search terms from a Magic: The Gathering rules question. Only list card names that appear in the question.")
        let response = try await session.respond(
            to: question, generating: SearchPlan.self,
            options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 150))
        return SearchHints(
            cardNames: Array(response.content.cardNames.prefix(4)),
            topics: Array(response.content.topics.prefix(5)))
    }
}

@available(iOS 26.0, *)
extension LanguageModelSession.GenerationError {
    /// A short explanation for the user.
    var userMessage: String {
        switch self {
        case .exceededContextWindowSize:
            "The question needs more reference text than the on-device model can read at once. Try a narrower question."
        case .guardrailViolation, .refusal:
            "The on-device model declined to answer this one. Try rephrasing, or check the sources."
        case .unsupportedLanguageOrLocale:
            "The on-device model does not support this language yet."
        case .rateLimited:
            "The on-device model is busy. Try again in a moment."
        case .assetsUnavailable:
            "The on-device model is not ready yet. Try again shortly."
        default:
            "The on-device model could not answer this time."
        }
    }
}

#if DEBUG
/// Debug builds keep what the model wrote and why parts were dropped, in Documents/rules-check.log,
/// so answers on a phone can be inspected and the checks tuned.
enum RulesCheckLog {
    static func write(question: String, draft: DraftAnswer, notes: [String]) {
        var lines = ["=== \(Date()) Q: \(question)"]
        lines += draft.concepts.map { "concept \($0.term) [\($0.sourceID)]: \($0.point)" }
        lines += draft.reasons.map { "reason [\($0.sourceID)]: \($0.point)" }
        lines.append("settled: \(draft.settled) answer: \(draft.answer)")
        lines += notes.map { "CHECK: \($0)" }
        let text = lines.joined(separator: "\n") + "\n\n"
        print(text)
        let url = URL.documentsDirectory.appending(path: "rules-check.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? Data(text.utf8).write(to: url)
        }
    }
}
#endif
