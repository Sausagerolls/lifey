import AVFoundation
import Observation
import Speech

/// Dictation for the rules chat. Recognition is forced to run on the device, so no audio
/// ever leaves the phone; on a device that cannot do that, the microphone button is hidden.
@MainActor
@Observable
final class VoiceInput {
    enum State: Equatable {
        case idle
        case listening
        case failed(String)
    }

    private(set) var state: State = .idle
    /// What has been heard so far in the current recording.
    private(set) var transcript = ""

    /// Called once when the speaker stops talking, or taps the button again, with the final text.
    var onFinished: (String) -> Void = { _ in }

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var silenceTimer: Task<Void, Never>?

    /// How long a pause ends the question.
    private let silence: Duration = .milliseconds(1_600)

    var isListening: Bool { state == .listening }

    /// False on devices that can only recognise speech on Apple's servers.
    var isSupported: Bool { recognizer?.supportsOnDeviceRecognition == true }

    func toggle() {
        if isListening { finish() } else { Task { await start() } }
    }

    func start() async {
        guard !isListening else { return }
        guard isSupported, let recognizer, recognizer.isAvailable else {
            state = .failed("Voice input is not available on this device.")
            return
        }
        guard await Self.authorize() else {
            state = .failed("Allow microphone and speech recognition for Lifey in Settings to ask by voice.")
            return
        }

        transcript = ""
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker])
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            request.taskHint = .search
            request.contextualStrings = Self.vocabulary
            self.request = request

            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                request.append(buffer)
            }
            engine.prepare()
            try engine.start()

            recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let isFinal = result?.isFinal == true
                Task { @MainActor in
                    guard let self, self.isListening else { return }
                    if let text {
                        self.transcript = text
                        self.armSilenceTimer()
                    }
                    if isFinal || (error != nil && text == nil) { self.finish() }
                }
            }
            state = .listening
            armSilenceTimer()
        } catch {
            teardown()
            state = .failed("Could not start the microphone: \(error.localizedDescription)")
        }
    }

    /// Stops listening and hands over what was heard.
    func finish() {
        guard isListening else { return }
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        teardown()
        state = .idle
        if !text.isEmpty { onFinished(text) }
    }

    /// Stops listening and throws the recording away.
    func cancel() {
        teardown()
        transcript = ""
        state = .idle
    }

    private func armSilenceTimer() {
        silenceTimer?.cancel()
        let wait = transcript.isEmpty ? Duration.seconds(6) : silence
        silenceTimer = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            self?.finish()
        }
    }

    private func teardown() {
        silenceTimer?.cancel()
        silenceTimer = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        recognition?.cancel()
        request = nil
        recognition = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private static func authorize() async -> Bool {
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
        }
        guard speech else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }

    /// Words the recogniser would otherwise mishear at a Magic table.
    private static let vocabulary = [
        "trample", "deathtouch", "lifelink", "first strike", "double strike", "hexproof", "indestructible",
        "flash", "haste", "vigilance", "menace", "ward", "flying", "reach", "commander", "commander tax",
        "the stack", "state-based actions", "mana value", "planeswalker", "loyalty", "scry", "surveil",
        "mill", "exile", "graveyard", "battlefield", "token", "counter", "proliferate", "cascade", "storm",
        "replacement effect", "triggered ability", "activated ability", "priority", "infect", "poison",
        "equip", "aura", "sacrifice", "instant", "sorcery", "enchantment", "artifact",
    ]
}
