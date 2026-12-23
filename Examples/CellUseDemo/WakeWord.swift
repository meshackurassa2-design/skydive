import AVFoundation
import Foundation

/// Stops Skydive from obeying sound from videos, music or other people.
/// When other audio is playing (or the user turns on "Always require"),
/// a command only counts if it starts with "Skydive", e.g. "Skydive, open WhatsApp".
@MainActor enum WakeWord {
    static let alwaysKey = "skydive.requireWakeWord"
    private static let variants = ["skydive", "sky dive", "sky-dive", "skydrive", "sky drive", "sky diver", "skydiver"]
    /// Saying just "Skydive" arms the next command for a few seconds.
    private static var armedUntil = Date.distantPast

    static var alwaysRequired: Bool { UserDefaults.standard.bool(forKey: alwaysKey) }

    static var required: Bool {
        alwaysRequired || AVAudioSession.sharedInstance().isOtherAudioPlaying
    }

    enum Result { case command(String), armed, ignored }

    static func filter(_ spoken: String) -> Result {
        if let rest = strip(spoken) {
            if rest.count < 2 {
                armedUntil = Date().addingTimeInterval(6)
                return .armed
            }
            armedUntil = .distantPast
            return .command(rest)
        }
        if Date() < armedUntil {
            armedUntil = .distantPast
            return .command(spoken)
        }
        return required ? .ignored : .command(spoken)
    }

    /// Returns the text after the wake word if it appears near the start.
    private static func strip(_ spoken: String) -> String? {
        for variant in variants {
            guard let range = spoken.range(of: variant, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
            let offset = spoken.distance(from: spoken.startIndex, to: range.lowerBound)
            guard offset <= 12 else { continue } // allow "hey skydive", "ok skydive"
            let rest = spoken[range.upperBound...]
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            return rest
        }
        return nil
    }
}

