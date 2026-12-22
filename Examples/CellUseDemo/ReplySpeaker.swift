import AVFoundation
import Foundation

/// Speaks Skydive's replies out loud with the built-in iOS voice (fully offline).
@MainActor final class ReplySpeaker: NSObject {
    private let synth = AVSpeechSynthesizer()
    private var currentID: ObjectIdentifier?
    private var onDone: (() -> Void)?

    override init() {
        super.init()
        synth.usesApplicationAudioSession = true
        synth.delegate = self
    }

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "skydive.speakReplies") as? Bool ?? true
    }

    func speak(_ raw: String, onDone: @escaping () -> Void) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { onDone(); return }
        // Finish any previous reply's callback first so the mic always comes back.
        let previous = self.onDone
        self.onDone = nil
        currentID = nil
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        previous?()

        let utterance = AVSpeechUtterance(string: String(text.prefix(400)))
        utterance.voice = AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode())
            ?? AVSpeechSynthesisVoice(language: "en-US")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        currentID = ObjectIdentifier(utterance)
        self.onDone = onDone
        synth.speak(utterance)
    }

    func stop() {
        let done = onDone
        onDone = nil
        currentID = nil
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        done?()
    }

    fileprivate func finished(_ id: ObjectIdentifier) {
        guard id == currentID else { return }
        currentID = nil
        let done = onDone
        onDone = nil
        done?()
    }
}

extension ReplySpeaker: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.finished(id) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.finished(id) }
    }
}
