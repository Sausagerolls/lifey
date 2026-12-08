import SwiftUI

/// Mid-game rules questions: type or speak, get an answer drawn from the Comprehensive Rules
/// and card rulings on this device. Spoken questions get spoken answers.
struct RulesChatView: View {
    @Bindable var chat: RulesChatModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var typing: Bool

    static let examples = [
        "How does deathtouch work with trample?",
        "What happens when my commander would die?",
        "Can I respond to a land being played?",
        "When do state-based actions get checked?",
    ]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.hairline)
            transcript
            inputBar
        }
        .background(Theme.surface.ignoresSafeArea())
        .onAppear { chat.refreshAvailability() }
        .onDisappear {
            chat.voiceIn.cancel()
            chat.voiceOut.stop()
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Rules")
                    .font(.tally(26, weight: .heavy))
                    .foregroundStyle(Theme.textPrimary)
                Text(chat.availability.isAvailable ? "On-device · works offline" : "Rules lookup · works offline")
                    .font(.tally(12, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            if chat.voiceOut.isSpeaking {
                CircleIconButton(symbol: "speaker.slash.fill", tint: Color(hex: 0x4CC9F0)) { chat.voiceOut.stop() }
                    .accessibilityLabel("Stop reading")
            }
            if !chat.messages.isEmpty {
                CircleIconButton(symbol: "trash") { chat.clear() }
                    .accessibilityLabel("Clear chat")
            }
            CircleIconButton(symbol: "xmark") { dismiss() }
                .accessibilityLabel("Close")
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 12)
    }

    // MARK: Transcript

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if chat.messages.isEmpty {
                        emptyState
                    }
                    ForEach(chat.messages) { message in
                        ChatBubble(message: message)
                            .id(message.id)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: chat.messages) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Ask about a rule, a keyword or a card. Tap the microphone to ask out loud and hear the answer.")
                .font(.tally(15, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
                .padding(.bottom, 4)
            if case .unavailable(let reason) = chat.availability {
                Label(reason, systemImage: "info.circle")
                    .font(.tally(13, weight: .medium))
                    .foregroundStyle(Color(hex: 0xFFB454))
            }
            ForEach(Self.examples, id: \.self) { example in
                Button {
                    Feedback.shared.select()
                    chat.send(example, byVoice: false)
                } label: {
                    Text(example)
                        .font(.tally(15, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .multilineTextAlignment(.leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.surfaceHigh))
                }
                .buttonStyle(.plain)
            }
            Text("Answers are written by Apple's on-device model from the rules on this phone. They can be wrong: at a tournament, ask a judge.")
                .font(.tally(12, weight: .regular))
                .foregroundStyle(Theme.textSecondary.opacity(0.8))
                .padding(.top, 6)
        }
    }

    // MARK: Input

    private var inputBar: some View {
        let listening = chat.voiceIn.isListening
        let canSend = !chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !chat.isWorking

        return VStack(spacing: 6) {
            if case .failed(let message) = chat.voiceIn.state {
                Text(message)
                    .font(.tally(12, weight: .medium))
                    .foregroundStyle(Color(hex: 0xFFB454))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(alignment: .bottom, spacing: 10) {
                Group {
                    if listening {
                        Text(chat.voiceIn.transcript.isEmpty ? "Listening…" : chat.voiceIn.transcript)
                            .foregroundStyle(chat.voiceIn.transcript.isEmpty ? Theme.textSecondary : Theme.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        TextField("Ask a rules question", text: $chat.draft, axis: .vertical)
                            .lineLimit(1...4)
                            .foregroundStyle(Theme.textPrimary)
                            .tint(Color(hex: 0x4CC9F0))
                            .focused($typing)
                            .submitLabel(.send)
                            .onSubmit(send)
                    }
                }
                .font(.tally(16, weight: .medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(minHeight: 46)
                .background(
                    RoundedRectangle(cornerRadius: 23, style: .continuous)
                        .fill(Theme.surfaceHigh)
                        .overlay(
                            RoundedRectangle(cornerRadius: 23, style: .continuous)
                                .stroke(listening ? Theme.danger.opacity(0.7) : Theme.hairline, lineWidth: 1)
                        )
                )

                if chat.isWorking {
                    RoundIconButton(symbol: "stop.fill", fill: Theme.surfaceHigh, tint: Theme.textPrimary) { chat.stop() }
                        .accessibilityLabel("Stop answer")
                } else if canSend && !listening {
                    RoundIconButton(symbol: "arrow.up", fill: Color(hex: 0x4CC9F0), tint: .black) { send() }
                        .accessibilityLabel("Send")
                } else if chat.voiceIn.isSupported {
                    MicButton(listening: listening) {
                        typing = false
                        chat.voiceOut.stop()
                        chat.voiceIn.toggle()
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(Theme.surface)
    }

    private func send() {
        guard !chat.isWorking else { return }
        Feedback.shared.select()
        chat.sendDraft()
    }
}

// MARK: - Bubbles

private struct ChatBubble: View {
    let message: ChatMessage

    var body: some View {
        switch message.role {
        case .player:
            HStack {
                Spacer(minLength: 48)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(message.text)
                        .font(.tally(16, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(hex: 0x4CC9F0)))
                }
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 12) {
                switch message.status {
                case .searching:
                    progress("Searching the rules…")
                case .answering:
                    progress("Checking the answer against the rules…")
                default:
                    Text(Self.formatted(message.text))
                        .font(.tally(16, weight: message.status == .done ? .semibold : .regular))
                        .foregroundStyle(message.status == .failed || message.status == .rulesOnly
                                         ? Color(hex: 0xFFB454) : Theme.textPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if !message.concepts.isEmpty {
                        SectionLabel("What these mean")
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(message.concepts.enumerated()), id: \.offset) { _, concept in
                                ReasonRow(reason: concept, source: message.source(concept.sourceID))
                            }
                        }
                    }

                    if !message.reasons.isEmpty {
                        SectionLabel("Why")
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(message.reasons.enumerated()), id: \.offset) { _, reason in
                                ReasonRow(reason: reason, source: message.source(reason.sourceID))
                            }
                        }
                    }

                    // Card text is always the database's, never the model's.
                    ForEach(message.sources.filter { $0.kind == .card }) { card in
                        VerbatimSource(item: card)
                    }

                    // A lookup or a fallback is the sources themselves.
                    if message.reasons.isEmpty && message.concepts.isEmpty {
                        ForEach(message.sources.filter { $0.kind != .card }) { item in
                            VerbatimSource(item: item)
                        }
                    }

                    if message.status == .done && !(message.reasons.isEmpty && message.concepts.isEmpty) {
                        Label("Checked against the official rules on this phone", systemImage: "checkmark.seal.fill")
                            .font(.tally(11, weight: .semibold))
                            .foregroundStyle(Color(hex: 0x3DDC97).opacity(0.85))
                    }
                }
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Theme.surfaceHigh)
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Theme.hairline, lineWidth: 1))
            )
            .padding(.trailing, 24)
        }
    }

    private func progress(_ title: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().tint(Theme.textSecondary)
            Text(title)
                .font(.tally(15, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
        }
    }

    static func formatted(_ text: String) -> AttributedString {
        (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)))
            ?? AttributedString(text)
    }
}

/// One fact behind an answer. Tapping it shows the exact source text it came from.
private struct ReasonRow: View {
    let reason: VerifiedReason
    let source: SourceItem?
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { open.toggle() }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle().fill(Color(hex: 0x4CC9F0)).frame(width: 6, height: 6).offset(y: -2)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(Text(reason.term.map { "\($0): " } ?? "").bold())\(reason.point)")
                            .font(.tally(15, weight: .regular))
                            .foregroundStyle(Theme.textPrimary)
                            .multilineTextAlignment(.leading)
                        if let source {
                            HStack(spacing: 4) {
                                Text(source.label)
                                Image(systemName: "chevron.down").rotationEffect(.degrees(open ? 180 : 0))
                            }
                            .font(.tally(12, weight: .bold))
                            .foregroundStyle(Color(hex: 0x4CC9F0))
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if open, let source {
                Text(source.body)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textSecondary)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
                    .padding(.leading, 14)
            }
        }
    }
}

private struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text.uppercased())
            .font(.tally(11, weight: .heavy))
            .tracking(1)
            .foregroundStyle(Theme.textSecondary)
    }
}

/// Database text exactly as stored: card Oracle text, rulings, glossary entries and rules.
private struct VerbatimSource: View {
    let item: SourceItem

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.label.uppercased())
                .font(.tally(11, weight: .heavy))
                .tracking(0.8)
                .foregroundStyle(item.kind == .card ? Color(hex: 0xFFB454) : Theme.textSecondary)
            Text(item.body)
                .font(.system(size: 14))
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surface))
    }
}

// MARK: - Buttons

private struct CircleIconButton: View {
    let symbol: String
    var tint: Color = Theme.textSecondary
    let action: () -> Void

    var body: some View {
        Button {
            Feedback.shared.select()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .black))
                .foregroundStyle(tint)
                .frame(width: 36, height: 36)
                .background(Circle().fill(Theme.surfaceHigh))
        }
        .buttonStyle(.plain)
    }
}

private struct RoundIconButton: View {
    let symbol: String
    let fill: Color
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .black))
                .foregroundStyle(tint)
                .frame(width: 46, height: 46)
                .background(Circle().fill(fill))
        }
        .buttonStyle(.plain)
    }
}

private struct MicButton: View {
    let listening: Bool
    let action: () -> Void
    @State private var pulse = false

    var body: some View {
        Button {
            Feedback.shared.select()
            action()
        } label: {
            ZStack {
                if listening {
                    Circle()
                        .fill(Theme.danger.opacity(0.35))
                        .scaleEffect(pulse ? 1.35 : 1)
                        .opacity(pulse ? 0 : 1)
                        .animation(.easeOut(duration: 1).repeatForever(autoreverses: false), value: pulse)
                        .onAppear { pulse = true }
                        .onDisappear { pulse = false }
                }
                Circle().fill(listening ? Theme.danger : Theme.surfaceHigh)
                Image(systemName: listening ? "waveform" : "mic.fill")
                    .font(.system(size: 18, weight: .black))
                    .foregroundStyle(listening ? .white : Theme.textPrimary)
            }
            .frame(width: 46, height: 46)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(listening ? "Stop listening and ask" : "Ask by voice")
    }
}
