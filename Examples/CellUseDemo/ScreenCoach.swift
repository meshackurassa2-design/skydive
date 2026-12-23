import CoreGraphics
import Foundation

/// Screen Q&A, two-way Translator (English <-> Swahili / any language),
/// and gentle English Coach powered by Gemini Vision or Groq/Grok/OpenRouter.
enum ScreenCoachRequest: Sendable, Equatable {
    case explainScreen(language: String)
    case translateScreen(targetLanguage: String)
    case translatePhrase(phrase: String, targetLanguage: String)
    case correctEnglish(sentence: String)
}

enum ScreenCoach {
    static let coachModeKey = "skydive.coach.enabled"

    static func parse(_ spoken: String, defaultLanguage: String) -> ScreenCoachRequest? {
        let s = spoken.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?")))
        let low = s.lowercased()

        // "explain this screen", "explain this", "what does this mean" (English & Swahili)
        if low.hasPrefix("explain this") || low == "explain screen" || low.hasPrefix("what does this mean") || low.hasPrefix("summarize this screen") || low.hasPrefix("summarise this screen") || low.hasPrefix("elezea hii") || low.hasPrefix("nielezee hii") || low.hasPrefix("maana yake nini") {
            let lang = (low.contains("swahili") || low.contains("kiswahili") || low.hasPrefix("elezea") || low.hasPrefix("nielezee") || low.hasPrefix("maana"))
                ? "Swahili"
                : (low.contains("english") ? "simple English" : defaultLanguage)
            return .explainScreen(language: lang)
        }

        // "translate this to swahili" / "tafsiri hii kwa kiswahili"
        if low.hasPrefix("translate this to ") || low.hasPrefix("translate screen to ") || low.hasPrefix("tafsiri hii kwa ") || low.hasPrefix("tafsiri kwa ") {
            let prefixes = ["translate this to ", "translate screen to ", "tafsiri hii kwa ", "tafsiri kwa "]
            if let p = prefixes.first(where: { low.hasPrefix($0) }) {
                var lang = String(s.dropFirst(p.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if lang.lowercased() == "kiswahili" { lang = "Swahili" }
                if lang.lowercased() == "kiingereza" { lang = "English" }
                if !lang.isEmpty { return .translateScreen(targetLanguage: lang) }
            }
        }
        if ["translate this", "translate this screen", "translate screen", "tafsiri hii", "tafsiri skrini"].contains(low) {
            return .translateScreen(targetLanguage: defaultLanguage)
        }

        // "how do I say ... in English" / "translate ... to Swahili"
        if let regex = try? NSRegularExpression(pattern: #"^(?:how do i say|how do you say|translate) (.+?) (?:in|to|into) ([A-Za-z]+)$"#, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
           let r1 = Range(match.range(at: 1), in: s),
           let r2 = Range(match.range(at: 2), in: s) {
            let phrase = String(s[r1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let lang = String(s[r2]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !phrase.isEmpty && !lang.isEmpty && !["this", "screen", "this screen"].contains(phrase.lowercased()) {
                return .translatePhrase(phrase: phrase, targetLanguage: lang)
            }
        }

        // "correct my english: ..." / "fix my sentence ..." / "sahihisha kiingereza changu ..."
        for prefix in ["correct my english ", "correct my sentence ", "fix my english ", "fix my sentence ", "how do i say better ", "sahihisha kiingereza changu ", "sahihisha sentensi yangu "] {
            if low.hasPrefix(prefix) {
                let body = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ":")))
                if body.count >= 3 { return .correctEnglish(sentence: body) }
            }
        }
        return nil
    }

    static func run(
        _ request: ScreenCoachRequest,
        cgImage: CGImage?,
        mode: SkydiveEngineMode,
        baseURL: String,
        modelName: String,
        apiKey: String
    ) async -> String {
        guard mode != .offline, mode != .chatgpt, (!apiKey.isEmpty || mode == .custom) else {
            return "Switch to Google Gemini or Groq in Settings to use Screen Coach and Translator."
        }
        let prompt: String
        var includeImage = false
        switch request {
        case .explainScreen(let lang):
            prompt = "Explain clearly what is shown on this phone screen in \(lang). Keep it short (2-3 spoken sentences, no markdown)."
            includeImage = true
        case .translateScreen(let target):
            prompt = "Translate the main readable text on this phone screen into \(target). Keep it concise and easy to listen to (no markdown)."
            includeImage = true
        case .translatePhrase(let phrase, let target):
            prompt = "Translate \"\(phrase)\" into natural \(target). Reply with the translation and a tiny pronunciation hint if helpful. Keep it under 2 short sentences."
        case .correctEnglish(let sentence):
            prompt = "Correct this English sentence naturally and explain the improvement in one short sentence: \"\(sentence)\". Be friendly and encouraging. No markdown."
        }

        let imageToSend = includeImage ? cgImage : nil
        if mode == .gemini {
            return await askGemini(prompt: prompt, cgImage: imageToSend, modelName: modelName, apiKey: apiKey)
                ?? "Couldn’t reach Gemini right now."
        }
        return await askOpenAICompat(prompt: prompt, cgImage: imageToSend, baseURL: baseURL, modelName: modelName, apiKey: apiKey)
            ?? "Couldn’t reach the AI provider right now."
    }

    private static func askGemini(prompt: String, cgImage: CGImage?, modelName: String, apiKey: String) async -> String? {
        let safe = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosen = safe.isEmpty ? SkydiveEngineMode.gemini.defaultVisionModel : safe
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(chosen):generateContent") else { return nil }
        var parts: [[String: Any]] = [["text": prompt]]
        if let cgImage, let b64 = ScreenOCRScanner.encodeJPEG(cgImage) {
            parts.append(["inline_data": ["mime_type": "image/jpeg", "data": b64]])
        }
        var genConfig: [String: Any] = ["temperature": 0.2, "maxOutputTokens": 180]
        if chosen.contains("gemini-3") && chosen.contains("flash") {
            genConfig["thinkingConfig"] = ["thinkingLevel": "minimal"]
        }
        let payload: [String: Any] = [
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": genConfig
        ]
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        req.httpBody = body
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let resParts = content["parts"] as? [[String: Any]] else { return nil }
        let out = resParts
            .filter { ($0["thought"] as? Bool) != true }
            .compactMap { $0["text"] as? String }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return out.isEmpty ? nil : out
    }

    private static func askOpenAICompat(prompt: String, cgImage: CGImage?, baseURL: String, modelName: String, apiKey: String) async -> String? {
        let clean = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let url = URL(string: clean + "/chat/completions") else { return nil }
        var userContent: [[String: Any]] = [["type": "text", "text": prompt]]
        if let cgImage, let b64 = ScreenOCRScanner.encodeJPEG(cgImage) {
            userContent.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + b64]])
        }
        let payload: [String: Any] = [
            "model": modelName,
            "temperature": 0.2,
            "max_tokens": 180,
            "messages": [["role": "user", "content": userContent]]
        ]
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        req.httpBody = body
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let msg = choices.first?["message"] as? [String: Any],
              let text = msg["content"] as? String else { return nil }
        let out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return out.isEmpty ? nil : out
    }
}

