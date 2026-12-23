import Foundation

/// Fast built-in parser for spoken search & play commands like:
/// - "open Boomplay and play Diamond"
/// - "play Diamond song on Boomplay"
/// - "open YouTube and search funny cats"
/// - "search Diamond on Spotify"
/// - "play Diamond" (inside the currently open app)
struct SearchPlayIntent: Sendable, Equatable {
    let appName: String?
    let query: String
    let isPlay: Bool

    private static let patterns: [(regex: String, appGroup: Int?, queryGroup: Int, isPlay: Bool)] = [
        // open APP and play/search (for) QUERY (English & Swahili)
        (#"^(?:please )?(?:open|launch|go to) (.+?) (?:and|then) (?:play|listen to) (.+)$"#, 1, 2, true),
        (#"^(?:please )?(?:open|launch|go to) (.+?) (?:and|then) (?:search(?: for)?|find|look up|open) (.+)$"#, 1, 2, false),
        (#"^(?:tafadhali )?fungua (.+?) (?:halafu|kisha|alafu|na) (?:weka|cheza|piga) (?:wimbo wa |nyimbo ya )?(.+)$"#, 1, 2, true),
        (#"^(?:tafadhali )?fungua (.+?) (?:halafu|kisha|alafu|na) (?:tafuta|fungua) (.+)$"#, 1, 2, false),
        // play QUERY on/in APP (English & Swahili)
        (#"^(?:please )?(?:play|listen to) (.+?) (?:on|in|using|via) (.+)$"#, 2, 1, true),
        (#"^(?:tafadhali )?(?:weka|cheza|piga) (?:wimbo wa |nyimbo ya )?(.+?) (?:kwenye|katika|kwa) (.+)$"#, 2, 1, true),
        // search (for) QUERY on/in APP (English & Swahili)
        (#"^(?:please )?(?:search(?: for)?|find|look up) (.+?) (?:on|in|using|via) (.+)$"#, 2, 1, false),
        (#"^(?:tafadhali )?tafuta (.+?) (?:kwenye|katika|kwa) (.+)$"#, 2, 1, false),
        // play QUERY (current app)
        (#"^(?:please )?play (.+)$"#, nil, 1, true),
        (#"^(?:tafadhali )?(?:weka|cheza|piga) (?:wimbo wa |nyimbo ya )?(.+)$"#, nil, 1, true),
        // search (for) QUERY (current app)
        (#"^(?:please )?(?:search(?: for)?|find|look up) (.+)$"#, nil, 1, false),
        (#"^(?:tafadhali )?tafuta (.+)$"#, nil, 1, false),
    ]

    static func parse(_ spoken: String) -> SearchPlayIntent? {
        let s = spoken.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?")))
        let range = NSRange(s.startIndex..., in: s)
        for item in patterns {
            guard let regex = try? NSRegularExpression(pattern: item.regex, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: s, range: range),
                  let qRange = Range(match.range(at: item.queryGroup), in: s) else { continue }
            var query = cleanQuery(String(s[qRange]), isPlay: item.isPlay)
            guard !query.isEmpty, query.count <= 60 else { continue }
            var appName: String?
            if let appGroup = item.appGroup, let aRange = Range(match.range(at: appGroup), in: s) {
                let candidate = String(s[aRange]).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                if !candidate.isEmpty { appName = candidate }
            }
            // Don't hijack "open <app> and tap ..." or "play pause"
            let lowQ = query.lowercased()
            if ["pause", "stop", "resume", "next", "previous"].contains(lowQ) { return nil }
            if item.appGroup == 1, let appName, appName.count > 28 { continue }
            if query.hasPrefix("for ") { query = String(query.dropFirst(4)) }
            return SearchPlayIntent(appName: appName, query: query, isPlay: item.isPlay)
        }
        return nil
    }

    private static func cleanQuery(_ raw: String, isPlay: Bool) -> String {
        var q = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let fillers = isPlay
            ? [" song", " songs", " music", " track", " video", " by", " please", " now"]
            : [" please", " now"]
        for suffix in fillers {
            if q.lowercased().hasSuffix(suffix) {
                q = String(q.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        for prefix in ["the song ", "a song ", "song ", "music ", "track ", "the video ", "video ", "for "] {
            if q.lowercased().hasPrefix(prefix) {
                q = String(q.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return q
    }
}

