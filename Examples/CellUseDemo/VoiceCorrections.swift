import Foundation
import Observation

struct VoiceAlias: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var heard: String
    var replacement: String

    init(id: UUID = UUID(), heard: String, replacement: String) {
        self.id = id
        self.heard = heard
        self.replacement = replacement
    }
}

enum SpeechLocalePreset: String, CaseIterable, Identifiable, Sendable {
    case device = "device"
    case enUS = "en-US"
    case enGB = "en-GB"
    case enKE = "en-KE"
    case swTZ = "sw-TZ"
    case swKE = "sw-KE"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .device: "iPhone Default"
        case .enUS: "English (US)"
        case .enGB: "English (UK)"
        case .enKE: "English (East Africa)"
        case .swTZ: "Swahili (Tanzania)"
        case .swKE: "Swahili (Kenya)"
        }
    }

    var locale: Locale {
        self == .device ? Locale.current : Locale(identifier: rawValue)
    }
}

/// Helps non-native English and Swahili/Swanglish speakers avoid misheard commands:
/// 1) Personal "When I say X, mean Y" dictionary (built-in starters + user rules)
/// 2) Offline `contextualStrings` biasing with app names and saved contacts/places
/// 3) Optional AI audio transcription via Gemini (`gemini-3.5-transcribe`) or Groq Whisper
@MainActor @Observable final class VoiceCorrections {
    static let shared = VoiceCorrections()
    static let aiTranscribeKey = "skydive.voice.aiTranscribe"
    static let localeKey = "skydive.voice.locale"
    private static let rulesKey = "skydive.voice.aliases.v1"

    private static let starterRules: [VoiceAlias] = [
        VoiceAlias(heard: "sky drive", replacement: "Skydive"),
        VoiceAlias(heard: "skydiver", replacement: "Skydive"),
        VoiceAlias(heard: "sky diver", replacement: "Skydive"),
        VoiceAlias(heard: "boom play", replacement: "Boomplay"),
        VoiceAlias(heard: "bumplay", replacement: "Boomplay"),
        VoiceAlias(heard: "bomplay", replacement: "Boomplay"),
        VoiceAlias(heard: "what's up", replacement: "WhatsApp"),
        VoiceAlias(heard: "whats up", replacement: "WhatsApp"),
        VoiceAlias(heard: "you tube", replacement: "YouTube"),
        VoiceAlias(heard: "tik tok", replacement: "TikTok"),
        VoiceAlias(heard: "em pesa", replacement: "M-Pesa"),
        VoiceAlias(heard: "m pesa", replacement: "M-Pesa"),
        VoiceAlias(heard: "sim banking", replacement: "SimBanking"),
        VoiceAlias(heard: "bongo stream", replacement: "Bongo Streaming"),
    ]

    var rules: [VoiceAlias] {
        didSet { save() }
    }

    var aiTranscribeEnabled: Bool {
        didSet { UserDefaults.standard.set(aiTranscribeEnabled, forKey: Self.aiTranscribeKey) }
    }

    var localePreset: SpeechLocalePreset {
        didSet { UserDefaults.standard.set(localePreset.rawValue, forKey: Self.localeKey) }
    }

    var selectedLocale: Locale {
        localePreset.locale
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.rulesKey),
           let decoded = try? JSONDecoder().decode([VoiceAlias].self, from: data) {
            self.rules = decoded
        } else {
            self.rules = Self.starterRules
        }
        self.aiTranscribeEnabled = UserDefaults.standard.object(forKey: Self.aiTranscribeKey) as? Bool ?? true
        let savedLoc = UserDefaults.standard.string(forKey: Self.localeKey) ?? SpeechLocalePreset.device.rawValue
        self.localePreset = SpeechLocalePreset(rawValue: savedLoc) ?? .device
    }

    private func save() {
        if let data = try? JSONEncoder().encode(rules) {
            UserDefaults.standard.set(data, forKey: Self.rulesKey)
        }
    }

    func addRule(heard: String, replacement: String) {
        let h = heard.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let r = replacement.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !h.isEmpty, !r.isEmpty else { return }
        rules.removeAll { $0.heard.caseInsensitiveCompare(h) == .orderedSame }
        rules.insert(VoiceAlias(heard: h, replacement: r), at: 0)
    }

    func resetDefaults() {
        rules = Self.starterRules
    }

    /// Replaces known mishearings inside a transcript before routing.
    func apply(to raw: String) -> String {
        var result = raw
        // Longest phrases first so "what's up business" beats partial matches.
        let ordered = rules.sorted { $0.heard.count > $1.heard.count }
        for rule in ordered where !rule.heard.isEmpty {
            let escaped = NSRegularExpression.escapedPattern(for: rule.heard)
            let pattern = "\\b\(escaped)\\b"
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(result.startIndex..., in: result)
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: rule.replacement)
            }
        }
        return result
    }

    /// Lets the user teach a correction by voice:
    /// "When I say jotion, I mean Joshan" or "Always hear boom play as Boomplay".
    func handleTeachCommand(_ spoken: String) -> String? {
        let s = spoken.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?")))
        let patterns = [
            #"^(?:when i say|if i say) (.+?),? (?:i mean|mean|replace with|change to) (.+)$"#,
            #"^(?:always hear|fix|correct) (.+?) (?:as|to|into) (.+)$"#
        ]
        let range = NSRange(s.startIndex..., in: s)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: s, range: range),
                  let r1 = Range(match.range(at: 1), in: s),
                  let r2 = Range(match.range(at: 2), in: s) else { continue }
            let heard = String(s[r1]).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            let target = String(s[r2]).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            guard !heard.isEmpty, !target.isEmpty, heard.count <= 40, target.count <= 40 else { continue }
            addRule(heard: heard, replacement: target)
            return "Got it. When you say \(heard), I’ll read it as \(target)."
        }
        return nil
    }

    /// Hints fed to Apple's offline `SFSpeechAudioBufferRecognitionRequest.contextualStrings`.
    func contextualHints() -> [String] {
        var items: [String] = [
            "Skydive", "WhatsApp", "WA Business", "Boomplay", "Spotify", "YouTube",
            "M-Pesa", "SimBanking", "Selcom Pesa", "Bongo Streaming", "Bolt", "Uber",
            "Instagram", "TikTok", "Facebook", "Settings", "Safari", "Gmail", "Notes",
            "Explain this screen", "Translate to Swahili", "Translate to English",
            "Correct my English", "Send message to", "Fill my email", "Stop session"
        ]
        let profile = UserProfileVault.shared
        for val in [profile.fullName, profile.homeAddress, profile.workAddress, profile.preferredCity, profile.defaultMusicApp] {
            let clean = val.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && clean.count <= 32 { items.append(clean) }
        }
        for rule in rules.prefix(25) {
            items.append(rule.replacement)
        }
        var seen = Set<String>()
        var unique: [String] = []
        for s in items where !s.isEmpty {
            let key = s.lowercased()
            if seen.insert(key).inserted {
                unique.append(s)
            }
            if unique.count >= 80 { break }
        }
        return unique
    }
}

/// Optional high-accuracy AI speech-to-text using Gemini (`gemini-3.5-transcribe`)
/// or Groq Whisper (`whisper-large-v3-turbo`). Falls back cleanly to Apple Speech.
enum AudioTranscriber {
    static func transcribe(wavData: Data, mode: SkydiveEngineMode, apiKey: String) async -> String? {
        guard wavData.count > 4000, !apiKey.isEmpty else { return nil }
        switch mode {
        case .gemini:
            return await transcribeGemini(wavData: wavData, apiKey: apiKey)
        case .groq:
            return await transcribeGroq(wavData: wavData, apiKey: apiKey)
        default:
            return nil
        }
    }

    private static func transcribeGemini(wavData: Data, apiKey: String) async -> String? {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-transcribe:generateContent") else {
            return nil
        }
        let prompt = "Transcribe the spoken words accurately in English or Swahili (preserve app names like Skydive, WhatsApp, Boomplay, M-Pesa, Bolt, Uber). Return ONLY the exact spoken words with no extra commentary. If silent or unclear noise, return nothing."
        let payload: [String: Any] = [
            "contents": [[
                "role": "user",
                "parts": [
                    ["text": prompt],
                    ["inline_data": ["mime_type": "audio/wav", "data": wavData.base64EncodedString()]]
                ]
            ]],
            "generationConfig": ["temperature": 0.0, "maxOutputTokens": 96]
        ]
        var req = URLRequest(url: url, timeoutInterval: 4.5)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        req.httpBody = body
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            return nil
        }
        let text = parts
            .filter { ($0["thought"] as? Bool) != true }
            .compactMap { $0["text"] as? String }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count >= 2 ? text : nil
    }

    private static func transcribeGroq(wavData: Data, apiKey: String) async -> String? {
        guard let url = URL(string: "https://api.groq.com/openai/v1/audio/transcriptions") else {
            return nil
        }
        let boundary = "SkydiveBoundary" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }
        appendField("model", "whisper-large-v3-turbo")
        appendField("response_format", "json")
        appendField("prompt", "Skydive, WhatsApp, WA Business, Boomplay, M-Pesa, SimBanking, Bolt, Uber, YouTube, Joshan")
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\n".utf8))
        body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
        body.append(wavData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: url, timeoutInterval: 4.5)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = body
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = root["text"] as? String else {
            return nil
        }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.count >= 2 ? clean : nil
    }
}
