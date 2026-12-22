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

    static let voiceKey = "skydive.voiceID"

    static var defaultVoice: AVSpeechSynthesisVoice? {
        AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode())
            ?? AVSpeechSynthesisVoice(language: "en-US")
    }

    static var selectedVoice: AVSpeechSynthesisVoice? {
        if let id = UserDefaults.standard.string(forKey: voiceKey),
           let voice = AVSpeechSynthesisVoice(identifier: id) {
            return voice
        }
        return defaultVoice
    }

    /// English + device-language voices, best quality first. Novelty voices are hidden.
    static func availableVoices() -> [AVSpeechSynthesisVoice] {
        let lang = String(AVSpeechSynthesisVoice.currentLanguageCode().prefix(2))
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("en") || $0.language.hasPrefix(lang) }
            .filter { !$0.voiceTraits.contains(.isNoveltyVoice) }
            .sorted { a, b in
                if a.quality.rawValue != b.quality.rawValue { return a.quality.rawValue > b.quality.rawValue }
                if a.name != b.name { return a.name < b.name }
                return a.language < b.language
            }
    }

    static func qualityLabel(_ voice: AVSpeechSynthesisVoice) -> String {
        switch voice.quality {
        case .premium: "Premium"
        case .enhanced: "Enhanced"
        default: "Standard"
        }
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
        utterance.voice = Self.selectedVoice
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

