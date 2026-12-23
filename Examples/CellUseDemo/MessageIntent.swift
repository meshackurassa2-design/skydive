import Foundation

/// Understands spoken messaging requests such as:
/// - "send a message to Mama saying I'm on my way"
/// - "send message to Joshan hello"
/// - "send message to Joshan"
/// - "tell John that I'll be late"
/// - "text Asha good morning on WA Business"
/// - "open chat with Baba"
struct MessageIntent: Sendable, Equatable {
    let name: String
    let text: String?
    let business: Bool

    private static let patterns: [String] = [
        // English & Swahili messaging patterns:
        // send (a) (whatsapp) message to NAME saying TEXT | send message to NAME
        #"^(?:please |can you |could you )?(?:send|write)(?: an?)?(?: whatsapp| new| quick)? (?:message|text|msg|sms)(?: to)? (.+?)(?:,? (?:saying|that says|which says|that|and say|and tell (?:him|her|them)|telling (?:him|her|them)|say|:) (.+))?$"#,
        // Swahili: mtumie ujumbe NAME sema TEXT | tuma meseji kwa NAME sema TEXT | mwandikie NAME TEXT
        #"^(?:tafadhali )?(?:mtumie|tuma) (?:ujumbe|meseji|message|sms)(?: kwa)? (.+?)(?:,? (?:sema|useme|kuwa|kwamba|andika|:) (.+))?$"#,
        #"^(?:tafadhali )?mwandikie (.+?)(?:,? (?:ujumbe |meseji )?(?:sema|kuwa|kwamba|:) (.+))$"#,
        // message / text / whatsapp NAME saying TEXT
        #"^(?:please )?(?:message|text|whatsapp) (.+?),? (?:saying|that says|that|and say|say|:) (.+)$"#,
        // tell NAME that TEXT
        #"^(?:please )?tell (.+?),? (?:that|saying) (.+)$"#,
        // open (the) chat with NAME / chat with NAME
        #"^(?:please )?(?:open |go to )?(?:the |my )?(?:chat|conversation) with (.+)$"#,
        // open NAME's chat
        #"^(?:please )?open (.+?)(?:'s| s) (?:chat|conversation)$"#,
        // text / message / whatsapp NAME (no body yet)
        #"^(?:please )?(?:message|text|whatsapp) ([A-Za-z0-9][A-Za-z0-9 '\-]{0,30})$"#,
    ]

    static func parse(_ spoken: String) -> MessageIntent? {
        var s = spoken.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?")))
        let lower = s.lowercased()
        let isBusiness = lower.contains("wa business") || lower.contains("whatsapp business")
        for suffix in [
            " on whatsapp business", " in whatsapp business", " on wa business", " in wa business",
            " on whatsapp", " in whatsapp", " via whatsapp", " using whatsapp", " through whatsapp",
            " kwenye whatsapp", " kwa whatsapp", " kwenye wa business"
        ] {
            s = s.replacingOccurrences(of: suffix, with: "", options: .caseInsensitive)
        }
        let range = NSRange(s.startIndex..., in: s)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: s, range: range) else { continue }
            guard let nameRange = Range(match.range(at: 1), in: s) else { continue }
            var name = clean(String(s[nameRange]))
            guard !name.isEmpty, name.count <= 48 else { continue }
            var text: String?
            if match.numberOfRanges > 2, let textRange = Range(match.range(at: 2), in: s) {
                let t = String(s[textRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                text = t.isEmpty ? nil : t
            }
            // If someone says "send message to Joshan how are you" without "saying",
            // treat the first word as the contact and the rest as the message body.
            if text == nil {
                let words = name.split(separator: " ").map(String.init)
                let starters: Set<String> = [
                    "hi", "hello", "hey", "yo", "habari", "mambo", "sasa", "niaje", "poa",
                    "how", "where", "when", "what", "why", "are", "i", "im", "i'm", "call",
                    "good", "please", "pls", "sorry", "thanks", "thank", "come", "ok", "okay",
                    "on", "we", "wait", "see", "dont", "don't", "can", "could", "will", "you"
                ]
                if words.count >= 2, starters.contains(words[1].lowercased()) {
                    name = words[0]
                    text = words.dropFirst().joined(separator: " ")
                }
            }
            return MessageIntent(name: name, text: text, business: isBusiness)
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
