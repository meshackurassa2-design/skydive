import Foundation
import Observation

/// Keychain-encrypted personal profile for autofilling booking forms and
/// remembering user preferences across sessions. Never stores card numbers or PINs.
@MainActor @Observable final class UserProfileVault {
    static let shared = UserProfileVault()

    var fullName: String { didSet { SkydiveKeyVault.write(fullName, for: "profile.name") } }
    var email: String { didSet { SkydiveKeyVault.write(email, for: "profile.email") } }
    var phone: String { didSet { SkydiveKeyVault.write(phone, for: "profile.phone") } }
    var homeAddress: String { didSet { SkydiveKeyVault.write(homeAddress, for: "profile.home") } }
    var workAddress: String { didSet { SkydiveKeyVault.write(workAddress, for: "profile.work") } }
    var preferredCity: String { didSet { SkydiveKeyVault.write(preferredCity, for: "profile.city") } }
    var preferredLanguage: String { didSet { UserDefaults.standard.set(preferredLanguage, forKey: "skydive.profile.lang") } }
    var defaultMusicApp: String { didSet { UserDefaults.standard.set(defaultMusicApp, forKey: "skydive.profile.music") } }
    var notes: String { didSet { SkydiveKeyVault.write(notes, for: "profile.notes") } }

    private init() {
        self.fullName = SkydiveKeyVault.read("profile.name")
        self.email = SkydiveKeyVault.read("profile.email")
        self.phone = SkydiveKeyVault.read("profile.phone")
        self.homeAddress = SkydiveKeyVault.read("profile.home")
        self.workAddress = SkydiveKeyVault.read("profile.work")
        self.preferredCity = SkydiveKeyVault.read("profile.city")
        self.preferredLanguage = UserDefaults.standard.string(forKey: "skydive.profile.lang") ?? "English"
        self.defaultMusicApp = UserDefaults.standard.string(forKey: "skydive.profile.music") ?? "Boomplay"
        self.notes = SkydiveKeyVault.read("profile.notes")
    }

    func value(for field: String) -> String? {
        let key = field.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let val: String
        switch key {
        case "name", "full_name", "fullname", "full name": val = fullName
        case "email", "mail", "email_address": val = email
        case "phone", "phone_number", "mobile", "number": val = phone
        case "home", "home_address", "home address": val = homeAddress
        case "work", "work_address", "work address", "office": val = workAddress
        case "city", "airport", "location": val = preferredCity
        default: return nil
        }
        let clean = val.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? nil : clean
    }

    func promptSummary() -> String {
        var lines: [String] = []
        if !fullName.isEmpty { lines.append("name: saved") }
        if !email.isEmpty { lines.append("email: saved") }
        if !phone.isEmpty { lines.append("phone: saved") }
        if !homeAddress.isEmpty { lines.append("home: \(homeAddress)") }
        if !workAddress.isEmpty { lines.append("work: \(workAddress)") }
        if !preferredCity.isEmpty { lines.append("city: \(preferredCity)") }
        lines.append("language: \(preferredLanguage)")
        lines.append("default_music_app: \(defaultMusicApp)")
        if !notes.isEmpty {
            lines.append("user_notes: \(String(notes.prefix(240)))")
        }
        return lines.joined(separator: "; ")
    }

    /// Handles spoken memory updates like "remember my home is Mikocheni"
    /// or "remember Mama is Mary John". Returns a confirmation message if matched.
    func handleRememberCommand(_ spoken: String) -> String? {
        let trimmed = spoken.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?")))
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("remember ") || lower.hasPrefix("save note ") else { return nil }
        let body: String
        if lower.hasPrefix("remember that ") {
            body = String(trimmed.dropFirst("remember that ".count))
        } else if lower.hasPrefix("remember ") {
            body = String(trimmed.dropFirst("remember ".count))
        } else {
            body = String(trimmed.dropFirst("save note ".count))
        }
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBody.isEmpty else { return nil }

        let lb = cleanBody.lowercased()
        if let range = lb.range(of: " is ") {
            let lhs = cleanBody[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let rhs = cleanBody[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !rhs.isEmpty {
                if lhs == "my name" || lhs == "name" {
                    fullName = rhs; return "Saved your name."
                }
                if lhs == "my email" || lhs == "email" {
                    email = rhs; return "Saved your email."
                }
                if lhs == "my phone" || lhs == "my number" || lhs == "phone" {
                    phone = rhs; return "Saved your phone number."
                }
                if lhs == "my home" || lhs == "home" || lhs == "my home address" {
                    homeAddress = rhs; return "Saved your home address as \(rhs)."
                }
                if lhs == "my work" || lhs == "my office" || lhs == "work" {
                    workAddress = rhs; return "Saved your work address as \(rhs)."
                }
                if lhs == "my city" || lhs == "city" {
                    preferredCity = rhs; return "Saved your city as \(rhs)."
                }
                if lhs == "my music app" || lhs == "default music app" {
                    defaultMusicApp = rhs; return "Saved \(rhs) as your default music app."
                }
            }
        }
        notes = notes.isEmpty ? cleanBody : (notes + "\n" + cleanBody)
        return "Remembered: \(cleanBody)."
    }
}

/// Short-term memory carried across app switches within a single multi-step task
/// (e.g., Bolt fare vs Uber fare, confirmation codes, dates).
struct TaskScratchpad: Sendable {
    private(set) var entries: [(key: String, value: String)] = []

    mutating func set(_ key: String, value: String) {
        let k = String(key.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32))
        let v = String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        guard !k.isEmpty, !v.isEmpty else { return }
        if let idx = entries.firstIndex(where: { $0.key.lowercased() == k.lowercased() }) {
            entries[idx] = (k, v)
        } else {
            entries.append((k, v))
            if entries.count > 12 { entries.removeFirst() }
        }
    }

    var summary: String {
        guard !entries.isEmpty else { return "empty" }
        return entries.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }
}

/// Local ring-buffer log of the last 40 agent steps so the user can debug missed taps.
struct AgentStepEntry: Identifiable, Sendable {
    let id = UUID()
    let time: Date
    let step: String
    let detail: String
    let changed: Bool?
}

@MainActor @Observable final class AgentStepLog {
    static let shared = AgentStepLog()
    private(set) var entries: [AgentStepEntry] = []

    func record(step: String, detail: String, changed: Bool? = nil) {
        entries.insert(AgentStepEntry(time: Date(), step: step, detail: detail, changed: changed), at: 0)
        if entries.count > 40 {
            entries.removeLast(entries.count - 40)
        }
    }

    func clear() {
        entries.removeAll()
    }
}

/// Lightweight OCR fingerprint to detect whether an action actually changed the screen.
enum ScreenFingerprint {
    static func of(_ elements: [ScreenElement]) -> String {
        elements.prefix(24)
            .map { el in
                let gx = Int((el.x * 10).rounded())
                let gy = Int((el.y * 10).rounded())
                return "\(el.text.lowercased().prefix(16))@\(gx),\(gy)"
            }
            .joined(separator: "|")
    }
}

/// Blocks risky financial, booking-finalization, or destructive taps until the user confirms.
enum SafetyGate {
    private static let riskyTerms: [String] = [
        "pay now", "pay ", "confirm payment", "send money", "transfer", "withdraw",
        "complete purchase", "place order", "buy now", "checkout", "check out",
        "confirm booking", "book now", "confirm ride", "request ride", "order now",
        "confirm order", "delete", "remove account", "uninstall", "deactivate",
        "submit payment", "lipa", "tuma pesa", "thibitisha", "malipo"
    ]

    static func riskyLabel(atX x: Double, y: Double, in elements: [ScreenElement]) -> String? {
        // Find OCR text nearest the intended tap point.
        guard let nearest = elements
            .map({ el in (el: el, dist: hypot(el.x - x, el.y - y)) })
            .filter({ $0.dist < 0.085 })
            .min(by: { $0.dist < $1.dist })?.el else {
            return nil
        }
        let low = nearest.text.lowercased()
        for term in riskyTerms {
            if low == term.trimmingCharacters(in: .whitespaces) || low.contains(term) {
                return nearest.text
            }
        }
        return nil
    }
}

