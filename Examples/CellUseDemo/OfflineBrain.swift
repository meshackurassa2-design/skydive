import CoreGraphics
import Foundation
import Observation
import Security
import UIKit
import Vision
import CellUse

enum SkydiveEngineMode: String, CaseIterable, Identifiable, Sendable {
    case offline = "offline"
    case gemini = "gemini"
    case groq = "groq"
    case grok = "grok"
    case openrouter = "openrouter"
    case custom = "custom"
    case chatgpt = "chatgpt"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .offline: "100% Offline (On-Device)"
        case .gemini: "Google Gemini Vision"
        case .groq: "Groq (Free Open-Source)"
        case .grok: "xAI Grok Vision"
        case .openrouter: "OpenRouter (Qwen-VL Free)"
        case .custom: "Custom / Ollama (Self-Hosted)"
        case .chatgpt: "ChatGPT Skydive"
        }
    }

    var shortBadge: String {
        switch self {
        case .offline: "Offline On-Device"
        case .gemini: "Google Gemini"
        case .groq: "Groq Open-Source"
        case .grok: "xAI Grok"
        case .openrouter: "OpenRouter Qwen-VL"
        case .custom: "Custom Endpoint"
        case .chatgpt: "ChatGPT"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .offline, .chatgpt: ""
        case .gemini: "https://generativelanguage.googleapis.com/v1beta"
        case .groq: "https://api.groq.com/openai/v1"
        case .grok: "https://api.x.ai/v1"
        case .openrouter: "https://openrouter.ai/api/v1"
        case .custom: "http://192.168.1.10:11434/v1"
        }
    }

    var defaultVisionModel: String {
        switch self {
        case .offline: "qwen2.5-0.5b-instruct-q4_k_m"
        case .gemini: "gemini-3.5-flash-lite"
        case .groq: "meta-llama/llama-4-scout-17b-16e-instruct"
        case .grok: "grok-2-vision-1212"
        case .openrouter: "qwen/qwen2.5-vl-72b-instruct:free"
        case .custom: "qwen2.5vl:7b"
        case .chatgpt: "skydive"
        }
    }

    var keySignupURL: URL? {
        switch self {
        case .gemini: URL(string: "https://aistudio.google.com/apikey")
        case .groq: URL(string: "https://console.groq.com/keys")
        case .grok: URL(string: "https://console.x.ai/")
        case .openrouter: URL(string: "https://openrouter.ai/settings/keys")
        default: nil
        }
    }

    var requiresAPIKey: Bool {
        switch self {
        case .gemini, .groq, .grok, .openrouter: true
        case .offline, .custom, .chatgpt: false
        }
    }
}

struct SkydiveKeyVault {
    private static func query(for slot: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "Skydive") + ".keys",
            kSecAttrAccount as String: slot,
        ]
    }

    static func read(_ slot: String) -> String {
        var q = query(for: slot)
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let str = String(data: data, encoding: .utf8) else { return "" }
        return str
    }

    static func write(_ value: String, for slot: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let q = query(for: slot)
        if trimmed.isEmpty {
            SecItemDelete(q as CFDictionary)
            return
        }
        let attrs: [String: Any] = [
            kSecValueData as String: Data(trimmed.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if SecItemUpdate(q as CFDictionary, attrs as CFDictionary) == errSecItemNotFound {
            SecItemAdd(q.merging(attrs) { _, v in v } as CFDictionary, nil)
        }
    }
}

@MainActor @Observable final class SkydiveEngineConfig {
    static let shared = SkydiveEngineConfig()

    var mode: SkydiveEngineMode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "skydive.engine.mode") }
    }
    var customBaseURL: String {
        didSet { UserDefaults.standard.set(customBaseURL, forKey: "skydive.engine.customURL") }
    }
    var customModel: String {
        didSet { UserDefaults.standard.set(customModel, forKey: "skydive.engine.customModel") }
    }
    var geminiModel: String {
        didSet { UserDefaults.standard.set(geminiModel, forKey: "skydive.engine.geminiModel") }
    }
    var geminiKey: String {
        didSet { SkydiveKeyVault.write(geminiKey, for: "gemini") }
    }
    var groqKey: String {
        didSet { SkydiveKeyVault.write(groqKey, for: "groq") }
    }
    var grokKey: String {
        didSet { SkydiveKeyVault.write(grokKey, for: "grok") }
    }
    var openrouterKey: String {
        didSet { SkydiveKeyVault.write(openrouterKey, for: "openrouter") }
    }
    var customKey: String {
        didSet { SkydiveKeyVault.write(customKey, for: "custom") }
    }

    private init() {
        let savedMode = UserDefaults.standard.string(forKey: "skydive.engine.mode") ?? "offline"
        self.mode = SkydiveEngineMode(rawValue: savedMode) ?? .offline
        self.customBaseURL = UserDefaults.standard.string(forKey: "skydive.engine.customURL") ?? SkydiveEngineMode.custom.defaultBaseURL
        self.customModel = UserDefaults.standard.string(forKey: "skydive.engine.customModel") ?? SkydiveEngineMode.custom.defaultVisionModel
        self.geminiModel = UserDefaults.standard.string(forKey: "skydive.engine.geminiModel") ?? SkydiveEngineMode.gemini.defaultVisionModel
        self.geminiKey = SkydiveKeyVault.read("gemini")
        self.groqKey = SkydiveKeyVault.read("groq")
        self.grokKey = SkydiveKeyVault.read("grok")
        self.openrouterKey = SkydiveKeyVault.read("openrouter")
        self.customKey = SkydiveKeyVault.read("custom")
    }

    var activeAPIKey: String {
        switch mode {
        case .gemini: geminiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        case .groq: groqKey.trimmingCharacters(in: .whitespacesAndNewlines)
        case .grok: grokKey.trimmingCharacters(in: .whitespacesAndNewlines)
        case .openrouter: openrouterKey.trimmingCharacters(in: .whitespacesAndNewlines)
        case .custom: customKey.trimmingCharacters(in: .whitespacesAndNewlines)
        case .offline, .chatgpt: ""
        }
    }

    var activeBaseURL: String {
        mode == .custom ? customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines) : mode.defaultBaseURL
    }

    var activeModelName: String {
        if mode == .gemini {
            let gm = geminiModel.trimmingCharacters(in: .whitespacesAndNewlines)
            return gm.isEmpty ? mode.defaultVisionModel : gm
        }
        let custom = customModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return mode == .custom ? (custom.isEmpty ? mode.defaultVisionModel : custom) : mode.defaultVisionModel
    }

    var isReadyWithoutChatGPT: Bool {
        switch mode {
        case .offline, .custom: true
        case .gemini, .groq, .grok, .openrouter: !activeAPIKey.isEmpty
        case .chatgpt: false
        }
    }
}

struct ScreenElement: Sendable {
    let id: Int
    let text: String
    let x: Double
    let y: Double
}

private struct SendableCGImage: @unchecked Sendable {
    let image: CGImage
}

enum ScreenOCRScanner {
    static func scan(_ cgImage: CGImage) async -> [ScreenElement] {
        let wrapped = SendableCGImage(image: cgImage)
        return await Task.detached(priority: .userInitiated) { () -> [ScreenElement] in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            do {
                try VNImageRequestHandler(cgImage: wrapped.image, options: [:]).perform([request])
            } catch {
                return []
            }
            let observations = request.results ?? []
            var rawItems: [(text: String, x: Double, y: Double)] = []
            for obs in observations {
                guard let top = obs.topCandidates(1).first, top.confidence >= 0.45 else { continue }
                let label = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !label.isEmpty else { continue }
                let box = obs.boundingBox
                let cx = min(0.97, max(0.03, Double(box.midX)))
                let cy = min(0.95, max(0.055, Double(1.0 - box.midY)))
                rawItems.append((label, cx, cy))
            }
            rawItems.sort {
                if abs($0.y - $1.y) > 0.025 { return $0.y < $1.y }
                return $0.x < $1.x
            }
            return rawItems.prefix(48).enumerated().map { idx, item in
                ScreenElement(id: idx + 1, text: item.text, x: item.x, y: item.y)
            }
        }.value
    }

    static func bestMatch(for query: String, in elements: [ScreenElement]) -> ScreenElement? {
        let target = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !target.isEmpty else { return nil }
        if let exact = elements.first(where: {
            $0.text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)) == target
        }) { return exact }
        if let prefix = elements.first(where: { $0.text.lowercased().hasPrefix(target) }) { return prefix }
        if let contains = elements.first(where: { $0.text.lowercased().contains(target) }) { return contains }
        let words = target.split(separator: " ").map(String.init).filter { $0.count >= 2 }
        if !words.isEmpty {
            return elements.first { el in
                let low = el.text.lowercased()
                return words.allSatisfy { low.contains($0) }
            }
        }
        return nil
    }

    static func formatPromptMap(_ elements: [ScreenElement]) -> String {
        if elements.isEmpty { return "(No readable text detected on screen)" }
        return elements.map { el in
            String(format: "[%d] \"%@\" at (%.2f, %.2f)", el.id, String(el.text.prefix(44)), el.x, el.y)
        }.joined(separator: "\n")
    }

    static func encodeJPEG(_ cgImage: CGImage, maxWidth: CGFloat = 720, quality: CGFloat = 0.60) -> String? {
        let w = CGFloat(cgImage.width)
        let h = CGFloat(cgImage.height)
        guard w > 0, h > 0 else { return nil }
        let scale = min(1.0, maxWidth / w)
        let targetSize = CGSize(width: round(w * scale), height: round(h * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            UIImage(cgImage: cgImage).draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return rendered.jpegData(compressionQuality: quality)?.base64EncodedString()
    }
}

enum PlannedStep: Sendable {
    case openKnownApp(QuickLaunch)
    case openSpotlightApp(String)
    case home
    case tapLabel(String)
    case tapPoint(Double, Double)
    case typeText(String)
    case pressEnter
    case scrollDown(Double)
    case scrollUp(Double)
    case swipeLeft
    case swipeRight
    case goBack
    case waitSeconds(Double)
    case readScreen
    case remember(String, String)
    case fillProfile(String)
    case reply(String)
    case stopSession
}

enum FastPathPlanner {
    static func parseDirectSteps(_ spoken: String) -> [PlannedStep]? {
        let cleaned = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        // Split compound instructions (English & Swahili) like "open settings and tap battery" or "fungua whatsapp halafu gusa chats"
        let normalized = cleaned
            .replacingOccurrences(of: ", then ", with: " || ")
            .replacingOccurrences(of: " and then ", with: " || ", options: .caseInsensitive)
            .replacingOccurrences(of: " then ", with: " || ", options: .caseInsensitive)
            .replacingOccurrences(of: " halafu ", with: " || ", options: .caseInsensitive)
            .replacingOccurrences(of: " kisha ", with: " || ", options: .caseInsensitive)
            .replacingOccurrences(of: " alafu ", with: " || ", options: .caseInsensitive)
            .replacingOccurrences(of: ", ", with: " || ")

        var clauses: [String] = []
        for segment in normalized.components(separatedBy: " || ") {
            let subParts = splitOnActionAnd(segment)
            clauses.append(contentsOf: subParts)
        }

        var steps: [PlannedStep] = []
        for rawClause in clauses {
            guard let step = parseSingleClause(rawClause) else { return nil }
            steps.append(step)
        }
        return steps.isEmpty ? nil : steps
    }

    private static func splitOnActionAnd(_ text: String) -> [String] {
        let verbs = [
            "open ", "launch ", "tap ", "click ", "press ", "select ", "scroll ", "swipe ", "type ", "write ", "enter ", "go ",
            "fungua ", "gusa ", "bonyeza ", "shuka ", "panda ", "andika ", "rudi ", "nenda "
        ]
        let lower = text.lowercased()
        for sep in [" and ", " na "] {
            for verb in verbs {
                if let range = lower.range(of: sep + verb) {
                    let first = String(text[..<range.lowerBound])
                    let restStart = text.index(range.lowerBound, offsetBy: sep.count)
                    let rest = String(text[restStart...])
                    return [first] + splitOnActionAnd(rest)
                }
            }
        }
        return [text]
    }

    private static func parseSingleClause(_ clause: String) -> PlannedStep? {
        let raw = clause.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let low = raw.lowercased()
        guard !low.isEmpty else { return nil }

        if ["stop session", "end session", "hang up", "stop listening", "acha", "simama", "maliza", "funga skydive"].contains(low) {
            return .stopSession
        }
        if ["go home", "home", "home screen", "go to home screen", "close app", "nyumbani", "nenda nyumbani", "funga app"].contains(low) {
            return .home
        }
        if ["go back", "navigate back", "back", "rudi", "rudi nyuma"].contains(low) {
            return .goBack
        }
        if ["read screen", "what is on my screen", "what's on my screen", "whats on my screen", "describe screen", "read this", "soma skrini", "soma hii"].contains(low) {
            return .readScreen
        }
        if ["press enter", "tap searchkey", "hit enter", "submit", "press return", "bonyeza enter", "tafuta sasa"].contains(low) {
            return .pressEnter
        }
        if ["scroll down", "move down", "page down", "shuka", "shuka chini", "teremka", "teremka chini"].contains(low) {
            return .scrollDown(0.38)
        }
        if ["scroll up", "move up", "page up", "panda", "panda juu", "rudi juu"].contains(low) {
            return .scrollUp(0.38)
        }
        if low == "scroll way down" || low == "scroll far down" {
            return .scrollDown(0.64)
        }
        if low == "scroll way up" || low == "scroll far up" {
            return .scrollUp(0.64)
        }
        if low == "swipe left" || low == "next page" || low == "sogeza kushoto" {
            return .swipeLeft
        }
        if low == "swipe right" || low == "previous page" || low == "sogeza kulia" {
            return .swipeRight
        }

        for prefix in ["open ", "launch ", "start ", "go to ", "fungua ", "nenda kwenye ", "nenda "] {
            if low.hasPrefix(prefix) {
                let target = String(raw.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !target.isEmpty else { return nil }
                if ["home", "home screen", "nyumbani"].contains(target.lowercased()) { return .home }
                if let known = QuickLaunch.matchAppName(target) {
                    return .openKnownApp(known)
                }
                return .openSpotlightApp(target)
            }
        }

        for prefix in ["tap on ", "tap ", "click on ", "click ", "select ", "choose ", "press ", "gusa ", "bonyeza ", "chagua "] {
            if low.hasPrefix(prefix) {
                let label = String(raw.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !label.isEmpty else { return nil }
                if label.lowercased() == "home" || label.lowercased() == "nyumbani" { return .home }
                if label.lowercased() == "enter" || label.lowercased() == "return" { return .pressEnter }
                return .tapLabel(label)
            }
        }

        for prefix in ["type ", "write ", "enter ", "input ", "andika "] {
            if low.hasPrefix(prefix) {
                let value = String(raw.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                guard !value.isEmpty else { return nil }
                return .typeText(value)
            }
        }

        return nil
    }
}

struct BrainDecisionDTO: Decodable, Sendable {
    let action: String
    let id: Int?
    let x: Double?
    let y: Double?
    let text: String?
    let app: String?
    let dir: String?
    let key: String?
    let value: String?
    let field: String?
}

enum BrainInference {
    static let systemPrompt = """
    You are Skydive, a fast autonomous iPhone agent controlling the user's screen step by step.
    You fully understand English, Swahili (Kiswahili), and mixed Swanglish. When using "reply", respond in the user's preferred language from their profile (or match the language they spoke).
    You receive the user's goal, scratchpad memory (facts saved earlier in this task), user profile summary, previous steps (marked [NO_CHANGE] if the screen did not change), the screenshot image, and visible OCR elements [id] "label" at (x, y) in 0..1 coordinates from top-left.
    Output ONLY a single compact JSON object choosing the NEXT single step:
    - Tap a listed OCR element: {"action":"tap_id","id":3}
    - Tap normalized coordinates: {"action":"tap","x":0.5,"y":0.5}
    - Type ASCII text into active field: {"action":"type","text":"hello"}
    - Fill a saved profile field (name, email, phone, home, work, city) into the active text box: {"action":"fill_profile","field":"email"}
    - Save a fact in scratchpad across app switches (prices, ETAs, booking refs, OTPs): {"action":"remember","key":"bolt_fare","value":"8500 TZS"}
    - Press Return/Search key: {"action":"enter"}
    - Open an app by name: {"action":"open","app":"Bolt"}
    - Go to Home Screen: {"action":"home"}
    - Scroll list: {"action":"scroll","dir":"down"} or {"action":"scroll","dir":"up"}
    - Go back one screen: {"action":"back"}
    - Answer a question, compare options, or ask the user for clarification (<=140 chars): {"action":"reply","text":"short answer"}
    - Task already complete on screen: {"action":"done"}
    How to work:
    - If the needed app is not open, use "open" first (Bolt, Uber, Safari, WhatsApp, Boomplay, YouTube, Gmail, Calendar, Notes, etc.).
    - For bookings & comparisons (rides, flights, hotels, shopping): read prices/ETAs/options, save them with "remember" before switching apps, then compare and report clearly using "reply" BEFORE finalizing payment.
    - To fill a booking or login form, use "fill_profile" for saved personal fields (never invent credentials, card numbers, or PINs).
    - If the previous step has [NO_CHANGE], do NOT repeat it — try a different element, scroll, or use coordinates from the screenshot.
    - Prefer tap_id with a listed element over raw coordinates.
    - When the goal is visibly achieved, answer {"action":"done"}.
    NEVER pay, transfer money, enter PINs, delete data, or finalize purchases without pausing for user confirmation.
    """

    static func parseDecision(_ raw: String, elements: [ScreenElement]) -> PlannedStep? {
        guard let start = raw.firstIndex(of: "{"),
              let end = raw.lastIndex(of: "}") else { return nil }
        let slice = String(raw[start...end])
        guard let data = slice.data(using: .utf8),
              let dto = try? JSONDecoder().decode(BrainDecisionDTO.self, from: data) else { return nil }
        switch dto.action.lowercased() {
        case "tap_id":
            guard let id = dto.id, let el = elements.first(where: { $0.id == id }) else { return nil }
            return .tapPoint(el.x, el.y)
        case "tap", "click":
            if let id = dto.id, let el = elements.first(where: { $0.id == id }) {
                return .tapPoint(el.x, el.y)
            }
            guard var x = dto.x, var y = dto.y else { return nil }
            if x > 1.5 || y > 1.5 {
                x = x / 1000.0
                y = y / 1000.0
            }
            guard (0.02...0.98).contains(x), (0.055...0.95).contains(y) else { return nil }
            return .tapPoint(x, y)
        case "type":
            guard let t = dto.text, !t.isEmpty else { return nil }
            return .typeText(String(t.prefix(64)))
        case "enter", "return":
            return .pressEnter
        case "open", "launch":
            guard let app = dto.app ?? dto.text, !app.isEmpty else { return nil }
            if let known = QuickLaunch.matchAppName(app) { return .openKnownApp(known) }
            return .openSpotlightApp(app)
        case "home":
            return .home
        case "scroll":
            let d = (dto.dir ?? dto.text ?? "down").lowercased()
            if d.contains("up") { return .scrollUp(0.35) }
            if d.contains("left") { return .swipeLeft }
            if d.contains("right") { return .swipeRight }
            return .scrollDown(0.35)
        case "back":
            return .goBack
        case "remember", "note", "save":
            let k = (dto.key ?? "note").trimmingCharacters(in: .whitespacesAndNewlines)
            let v = (dto.value ?? dto.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !v.isEmpty else { return nil }
            return .remember(k, v)
        case "fill_profile", "autofill":
            let f = (dto.field ?? dto.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !f.isEmpty else { return nil }
            return .fillProfile(f)
        case "read_screen":
            return .readScreen
        case "reply", "answer", "help":
            if let t = dto.text, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .reply(t.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return nil
        case "done", "finish":
            return nil
        default:
            return nil
        }
    }

    static func decideNextStep(
        goal: String,
        history: [String],
        cgImage: CGImage,
        elements: [ScreenElement],
        mode: SkydiveEngineMode,
        baseURL: String,
        modelName: String,
        apiKey: String,
        localModelPath: String?,
        scratchpad: String = "empty",
        profileSummary: String = ""
    ) async throws -> (step: PlannedStep?, isDone: Bool) {
        // The small offline model has a limited context window; keep the screen map compact.
        let mapText = ScreenOCRScanner.formatPromptMap(mode == .offline ? Array(elements.prefix(28)) : elements)
        let profileLine = profileSummary.isEmpty ? "" : "User profile: \(profileSummary)\n"
        let userText = """
        User request: \(goal)
        Scratchpad memory: \(scratchpad)
        \(profileLine)Previous steps (\(history.count)): \(history.isEmpty ? "none" : history.joined(separator: " -> "))
        Visible screen OCR elements:
        \(mapText)
        Return JSON for the single next action (or {"action":"done"} if finished):
        """

        if mode == .offline {
            if let localModelPath {
                let raw = try await LocalLlamaActor.shared.completeJSON(
                    modelPath: localModelPath,
                    system: systemPrompt,
                    user: userText
                )
                if raw.lowercased().contains("\"done\"") || raw.lowercased().contains("\"finish\"") {
                    return (nil, true)
                }
                if let parsed = parseDecision(raw, elements: elements) {
                    return (parsed, false)
                }
            }
            // Smart OCR heuristic fallback if GGUF model isn't downloaded yet
            if history.isEmpty, let match = ScreenOCRScanner.bestMatch(for: goal, in: elements) {
                return (.tapPoint(match.x, match.y), false)
            }
            return (
                .reply("Download the Offline AI Brain in Settings for flexible goals, or say 'Open <app>' / 'Tap <button>'."),
                true
            )
        }

        // Native Google Gemini API (supports both AQ. auth keys and AIza keys).
        if mode == .gemini {
            let content = try await callGeminiVision(
                userText: userText,
                cgImage: cgImage,
                modelName: modelName,
                apiKey: apiKey
            )
            if content.lowercased().contains("\"action\":\"done\"") || content.lowercased().contains("\"action\": \"done\"") {
                return (nil, true)
            }
            return (parseDecision(content, elements: elements), false)
        }

        // OpenAI-compatible Vision API (Groq / xAI Grok / OpenRouter / Custom Ollama)
        let cleanBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let endpoint = URL(string: cleanBase + "/chat/completions") else {
            throw GlideError("Invalid AI endpoint URL in Settings.")
        }

        var userContent: [[String: Any]] = [
            ["type": "text", "text": userText]
        ]
        if let jpegBase64 = ScreenOCRScanner.encodeJPEG(cgImage) {
            userContent.append([
                "type": "image_url",
                "image_url": ["url": "data:image/jpeg;base64," + jpegBase64]
            ])
        }

        let payload: [String: Any] = [
            "model": modelName,
            "temperature": 0.1,
            "max_tokens": 140,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userContent]
            ]
        ]

        var req = URLRequest(url: endpoint, timeoutInterval: 18)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            req.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization")
        }
        if mode == .openrouter {
            req.setValue("https://dapaz.company", forHTTPHeaderField: "HTTP-Referer")
            req.setValue("Skydive by Dapaz and Company", forHTTPHeaderField: "X-Title")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: req)
        try Task.checkCancellation()
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            throw GlideError("AI provider returned HTTP \(code). Check your API key or model in Settings.")
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let msg = choices.first?["message"] as? [String: Any],
              let content = msg["content"] as? String else {
            throw GlideError("Unexpected response from AI provider.")
        }
        if content.lowercased().contains("\"action\":\"done\"") || content.lowercased().contains("\"action\": \"done\"") {
            return (nil, true)
        }
        return (parseDecision(content, elements: elements), false)
    }

    private static func callGeminiVision(
        userText: String,
        cgImage: CGImage,
        modelName: String,
        apiKey: String
    ) async throws -> String {
        let safeModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosen = safeModel.isEmpty ? SkydiveEngineMode.gemini.defaultVisionModel : safeModel
        guard let endpoint = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(chosen):generateContent") else {
            throw GlideError("Invalid Gemini model name in Settings.")
        }
        var parts: [[String: Any]] = [["text": userText]]
        // Compact 480px JPEG cuts upload latency & token count dramatically while keeping UI buttons sharp.
        if let jpegBase64 = ScreenOCRScanner.encodeJPEG(cgImage, maxWidth: 480, quality: 0.45) {
            parts.append([
                "inline_data": [
                    "mime_type": "image/jpeg",
                    "data": jpegBase64
                ]
            ])
        }
        var genConfig: [String: Any] = [
            "temperature": 0.1,
            "maxOutputTokens": 180,
            "responseMimeType": "application/json"
        ]
        // Live-benchmarked: thinkingLevel="minimal" speeds up Gemini 3.5 Flash Lite from ~3966ms to ~518ms (7.6x faster)!
        if chosen.contains("gemini-3") && chosen.contains("flash") {
            genConfig["thinkingConfig"] = ["thinkingLevel": "minimal"]
        }
        let payload: [String: Any] = [
            "system_instruction": ["parts": [["text": systemPrompt]]],
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": genConfig
        ]
        var req = URLRequest(url: endpoint, timeoutInterval: 22)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: req)
        try Task.checkCancellation()
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            let errBody = extractAPIError(data)
            throw GlideError("Gemini returned HTTP \(code)\(errBody.isEmpty ? ". Check your API key or model in Settings." : ": \(errBody)")")
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let resParts = content["parts"] as? [[String: Any]] else {
            throw GlideError("Unexpected response from Gemini.")
        }
        let combined = resParts
            .filter { ($0["thought"] as? Bool) != true }
            .compactMap { $0["text"] as? String }
            .joined(separator: "\n")
        guard !combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GlideError("Gemini returned an empty response.")
        }
        return combined
    }

    private static func extractAPIError(_ data: Data) -> String {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let err = root["error"] as? [String: Any],
              let msg = err["message"] as? String else { return "" }
        return String(msg.prefix(90))
    }
}
