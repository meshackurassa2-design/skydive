import Foundation

/// Understands spoken messaging requests such as
/// "send a message to Mama saying I'm on my way",
/// "tell John that I'll be late", "text Asha good morning" or "open chat with Baba".
struct MessageIntent: Sendable, Equatable {
    let name: String
    let text: String?

    private static let patterns: [String] = [
        // send (a) (whatsapp) message to NAME saying TEXT   |   send message to NAME
        #"^(?:please |can you |could you )?(?:send|write)(?: an?)?(?: whatsapp| new)? (?:message|text|msg|sms)(?: to)? (.+?)(?:,? (?:saying|that says|which says|that|and say|and tell (?:him|her|them)|telling (?:him|her|them)|say|:) (.+))?$"#,
        // message / text / whatsapp NAME saying TEXT
        #"^(?:please )?(?:message|text|whatsapp) (.+?),? (?:saying|that says|that|and say|say|:) (.+)$"#,
        // tell NAME that TEXT
        #"^(?:please )?tell (.+?),? (?:that|saying) (.+)$"#,
        // open (the) chat with NAME / chat with NAME
        #"^(?:please )?(?:open |go to )?(?:the |my )?(?:chat|conversation) with (.+)$"#,
        // open NAME's chat
        #"^(?:please )?open (.+?)(?:'s| s) (?:chat|conversation)$"#,
    ]

    static func parse(_ spoken: String) -> MessageIntent? {
        var s = spoken.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?")))
        for suffix in [" on whatsapp", " in whatsapp", " via whatsapp", " using whatsapp", " through whatsapp"] {
            s = s.replacingOccurrences(of: suffix, with: "", options: .caseInsensitive)
        }
        let range = NSRange(s.startIndex..., in: s)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: s, range: range) else { continue }
            guard let nameRange = Range(match.range(at: 1), in: s) else { continue }
            let name = clean(String(s[nameRange]))
            guard !name.isEmpty, name.count <= 40 else { continue }
            var text: String?
            if match.numberOfRanges > 2, let textRange = Range(match.range(at: 2), in: s) {
                let t = String(s[textRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                text = t.isEmpty ? nil : t
            }
            return MessageIntent(name: name, text: text)
        }
        return nil
    }

    private static func clean(_ raw: String) -> String {
        var n = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        for prefix in ["my ", "the ", "to "] where n.lowercased().hasPrefix(prefix) {
            n = String(n.dropFirst(prefix.count))
        }
        return n.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isConfirm(_ spoken: String) -> Bool {
        let s = normalized(spoken)
        return ["send", "send it", "yes", "yes send", "yes send it", "ok send", "okay send", "send message",
                "send the message", "go ahead", "confirm", "ndio", "tuma"].contains(s)
    }

    static func isCancel(_ spoken: String) -> Bool {
        let s = normalized(spoken)
        return ["cancel", "no", "don't send", "dont send", "do not send", "stop", "never mind", "nevermind", "hapana"].contains(s)
    }

    private static func normalized(_ s: String) -> String {
        s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }
}
