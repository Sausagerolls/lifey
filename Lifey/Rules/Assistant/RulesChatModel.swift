import Foundation
import FoundationModels
import Observation

/// One bubble in the rules chat.
struct ChatMessage: Identifiable, Equatable {
    enum Role { case player, assistant }
    enum Status: Equatable {
        case searching
        case answering
        /// A checked answer, or a direct lookup from the database.
        case done
        /// No checked answer: the bubble shows the closest rules verbatim instead.
        case rulesOnly
        case failed
    }

    let id = UUID()
    let role: Role
    var text: String
    var status: Status = .done
    /// What each keyword in the question means, each tied to one source.
    var concepts: [VerifiedReason] = []
    /// Facts behind the answer, each tied to one source.
    var reasons: [VerifiedReason] = []
    /// Database text shown verbatim with the answer.
    var sources: [SourceItem] = []
    /// True when the question was spoken, so the answer is read back.
    var askedByVoice = false

    func source(_ id: String) -> SourceItem? { sources.first { $0.id == id } }
}

/// The rules chat. Every question is answered on its own, from a fresh model session, because
/// the on-device model has a small context window that is better spent on the rules themselves.
/// The transcript lives for the length of the game and is never fed back into the model.
@MainActor
@Observable
final class RulesChatModel {
    private(set) var messages: [ChatMessage] = []
    private(set) var availability = AssistantAvailability.current
    var draft = ""

    let voiceIn = VoiceInput()
    let voiceOut = VoiceOutput()

    private var task: Task<Void, Never>?
    private let retriever = Retriever(store: .shared)

    var isWorking: Bool {
        guard let last = messages.last else { return false }
        return last.status == .searching || last.status == .answering
    }

    init() {
        voiceIn.onFinished = { [weak self] text in
            self?.send(text, byVoice: true)
        }
    }

    func refreshAvailability() { availability = AssistantAvailability.current }

    func sendDraft() {
        let text = draft
        draft = ""
        send(text, byVoice: false)
    }

    func send(_ text: String, byVoice: Bool) {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isWorking else { return }
        voiceOut.stop()
        refreshAvailability()

        messages.append(ChatMessage(role: .player, text: question))
        messages.append(ChatMessage(role: .assistant, text: "", status: .searching, askedByVoice: byVoice))
        let id = messages[messages.count - 1].id

        if #available(iOS 26.0, *), availability.isAvailable {
            task = Task { await answerWithModel(question, at: id) }
        } else {
            task = Task { await answerWithRules(question, at: id) }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        voiceIn.cancel()
        voiceOut.stop()
        if isWorking, let i = messages.indices.last {
            if messages[i].text.isEmpty {
                messages[i].text = "Stopped."
                messages[i].status = .failed
            } else {
                messages[i].status = .done
            }
        }
    }

    func clear() {
        stop()
        messages = []
        draft = ""
    }

    // MARK: Answering

    @available(iOS 26.0, *)
    private func answerWithModel(_ question: String, at id: UUID) async {
        let assistant = RulesAssistant(retriever: retriever)
        do {
            let result = try await assistant.answer(question) { event in
                await self.handle(event, at: id)
            }
            show(result, at: id)
        } catch is CancellationError {
            return
        } catch let error as LanguageModelSession.GenerationError {
            await fallBackToRules(question, at: id, note: error.userMessage)
        } catch {
            await fallBackToRules(question, at: id, note: "The on-device model could not answer this time.")
        }
    }

    /// Without the model, lookups still work and anything else gets the closest rules verbatim.
    private func answerWithRules(_ question: String, at id: UUID) async {
        await fallBackToRules(question, at: id, note: availability.reason)
    }

    private func fallBackToRules(_ question: String, at id: UUID, note: String) async {
        do {
            let context = try await retriever.retrieve(question: question)
            if let direct = DirectLookup.answer(question, context: context) {
                show(direct, at: id)
                return
            }
            let sources = SourceSet(context, budget: 6_000).top(5)
            let lead = note.isEmpty ? "" : note + " "
            show(.unverified(
                note: sources.isEmpty
                    ? "Nothing in the rules on this phone matched that question. Try naming the card or the keyword."
                    : lead + "These are the closest rules.",
                sources: sources), at: id)
        } catch is CancellationError {
            return
        } catch {
            fail(id, error.localizedDescription)
        }
    }

    private func show(_ result: GroundedResult, at id: UUID) {
        guard !Task.isCancelled else { return }
        update(id) {
            switch result {
            case .direct(let text, let sources):
                $0.text = text
                $0.sources = sources
                $0.status = .done
            case .verified(let answer, let concepts, let reasons, let sources):
                $0.text = answer
                $0.concepts = concepts
                $0.reasons = reasons
                $0.sources = sources
                $0.status = .done
            case .unverified(let note, let sources):
                $0.text = note
                $0.sources = sources
                $0.status = sources.isEmpty ? .failed : .rulesOnly
            }
        }
        readBack(id)
    }

    @available(iOS 26.0, *)
    private func handle(_ event: RulesAssistant.Event, at id: UUID) {
        guard !Task.isCancelled else { return }
        switch event {
        case .searching: update(id) { $0.status = .searching }
        case .writing: update(id) { $0.status = .answering }
        }
    }

    private func fail(_ id: UUID, _ message: String) {
        update(id) {
            $0.text = message
            $0.status = .failed
        }
    }

    /// Messages are found by id, so a late answer after "Clear" lands nowhere.
    private func update(_ id: UUID, _ change: (inout ChatMessage) -> Void) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        change(&messages[i])
    }

    private func readBack(_ id: UUID) {
        guard let message = messages.first(where: { $0.id == id }), message.askedByVoice else { return }
        var spoken = [message.text]
        switch message.status {
        case .done where !(message.reasons.isEmpty && message.concepts.isEmpty):
            spoken += message.concepts.map { "\($0.term ?? ""): \($0.point)" }
            spoken += message.reasons.map(\.point)
        case .done, .rulesOnly:
            // A lookup or a list of rules: read the first one as written.
            if let first = message.sources.first { spoken.append(first.body) }
        default:
            break
        }
        voiceOut.speak(spoken.joined(separator: " "))
    }
}

/// Lets the game screen present the chat with `sheet(item:)`.
extension RulesChatModel: Identifiable {}

extension AssistantAvailability {
    var reason: String {
        if case .unavailable(let reason) = self { return reason }
        return ""
    }
}
