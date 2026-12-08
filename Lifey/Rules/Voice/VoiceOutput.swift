import AVFoundation
import Observation

/// Reads answers aloud after a question was asked by voice.
@MainActor
@Observable
final class VoiceOutput: NSObject {
    private(set) var isSpeaking = false
    private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String) {
        let spoken = Self.spokenText(text)
        guard !spoken.isEmpty else { return }
        stop()
        // .playback speaks even with the ring/silent switch on silent, which is what a
        // player who just asked out loud expects.
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)

        let utterance = AVSpeechUtterance(string: spoken)
        // The rules data is English, so use an English voice in the reader's accent if there is one.
        let language = AVSpeechSynthesisVoice.currentLanguageCode()
        utterance.voice = AVSpeechSynthesisVoice(language: language.hasPrefix("en") ? language : "en-US")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.02
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    func stop() {
        guard synthesizer.isSpeaking else { return }
        synthesizer.stopSpeaking(at: .immediate)
    }

    private func finished() {
        isSpeaking = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// The answer without markdown or bracketed citations, which sound like noise read aloud.
    static func spokenText(_ text: String) -> String {
        var s = text
        s = s.replacing(/\[[^\]]*\]/, with: "")
        s = s.replacing(/[*_`#>]+/, with: "")
        s = s.replacing(/\{T\}/, with: "tap")
        s = s.replacing(/\{([0-9WUBRGCX])\}/) { " \($0.output.1) " }
        s = s.replacing(/[ \t]+([.,;:])/) { String($0.output.1) }
        s = s.replacing(/[ \t]{2,}/, with: " ")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension VoiceOutput: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finished() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finished() }
    }
}
