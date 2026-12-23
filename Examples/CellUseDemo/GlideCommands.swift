import Foundation
import CellUse

struct GlideCursor {
    let width: Int
    let height: Int
    var x: Double?
    var y: Double?
    private(set) var dragStart: CGPoint?

    var isVerticalDrag: Bool {
        guard let start = dragStart, let x, let y else { return false }
        return abs(y - start.y) > abs(x - start.x)
    }

    // The listening surface has no remote tap targets. Only a navigation
    // request may leave it. Keep all text and touch input outside the app.
    static func permitsCommand(_ command: [String:Any], outsideApp: Bool) -> Bool {
        if outsideApp || requestsHome(command) { return true }
        switch command["type"] as? String {
        case "computer.inspect", "computer.wait", "computer.sleep": return true
        default: return false
        }
    }

    static func requestsHome(_ command: [String:Any]) -> Bool {
        guard command["modifiers"] == nil || (command["modifiers"] as? [Any])?.isEmpty == true else { return false }
        switch command["type"] as? String {
        case "computer.press": return (command["key"] as? String)?.lowercased() == "home"
        case "computer.hotkey":
            let keys = command["keys"] as? [String]
            guard keys == nil || keys?.count == 1 else { return false }
            let name = (command["name"] as? String ?? keys?.first ?? "").lowercased()
            return name == "home" || name == "show_desktop"
        default: return false
        }
    }

    // A desktop drag can span several server messages, including a long hold
    // without movement. Keep a physical contact down across those messages.
    mutating func contact(_ command: [String:Any]) throws -> [PhoneInputEvent]? {
        let kind = command["type"] as? String
        let invalid = GlideError("Invalid touch sequence.")
        func point(_ x: Double?, _ y: Double?) throws -> CGPoint {
            guard let x, let y, (0...1).contains(x/Double(width)),
                  (0.055...0.95).contains(y/Double(height)) else { throw invalid }
            return CGPoint(x:x/Double(width),y:y/Double(height))
        }
        if dragStart == nil {
            if kind == "computer.release" { throw invalid }
            guard kind == "computer.drag" || kind == "computer.hold",
                  command["to"] == nil, command["x"] == nil, command["y"] == nil else { return nil }
            _ = try decode(command)
            let p = try point(x,y)
            return [.touch(x:p.x,y:p.y,phase:.began)]
        }
        switch kind {
        case "computer.move":
            let a = try point(x,y)
            _ = try decode(command)
            let b = try point(x,y)
            let count = min(12,max(1,Int(ceil(hypot(b.x-a.x,b.y-a.y)*22))))
            let slowFinish = isVerticalDrag
            return (1...count).map { i in
                let t = Double(i)/Double(count)
                let f = slowFinish ? t * (2 - t) : t
                return .touch(x:a.x+(b.x-a.x)*f,y:a.y+(b.y-a.y)*f,phase:.moved)
            }
        case "computer.release":
            let p = try point(x,y)
            dragStart = nil
            return [.touch(x:p.x,y:p.y,phase:.ended)]
        case "computer.wait","computer.sleep","computer.inspect": return nil
        default: throw invalid
        }
    }

    private func swipe(_ from: CGPoint, _ to: CGPoint) throws -> PhoneAction {
        let action = PhoneAction.swipe(fromX:from.x/Double(width),fromY:from.y/Double(height),
            toX:to.x/Double(width),toY:to.y/Double(height),duration:0.35)
        guard action.inputValidationError == nil,
              min(from.y,to.y) >= Double(height)*0.055, max(from.y,to.y) <= Double(height)*0.95 else {
            throw GlideError("Swipe outside app area.")
        }
        return action
    }

    mutating func decode(_ command: [String:Any]) throws -> PhoneAction? {
        let invalid = GlideError("Unsupported control request")
        func axis(_ value: Any?, _ previous: Double?, _ limit: Int) throws -> Double? {
            guard let value else { return previous }
            let axis = value as? [String:Any]
            var n = value as? Double ?? axis?["absolute"] as? Double
            if let delta = axis?["relative"] as? Double, let previous { n = previous + delta }
            guard let n, n.isFinite, n >= 0, n < Double(limit) else { throw invalid }
            return n
        }
        guard (command["modifiers"] as? [Any] ?? []).isEmpty else { throw invalid }
        switch command["type"] as? String {
        case "computer.move","computer.click":
            let a = try axis(command["x"],x,width)
            let b = try axis(command["y"],y,height)
            x = a; y = b
            if command["type"] as? String == "computer.move" { return nil }
            guard let a, let b, (command["button"] as? String ?? "left") == "left",
                  ((command["count"] ?? command["clicks"]) as? Int ?? 1) == 1,
                  (0.055...0.95).contains(b/Double(height)) else { throw invalid }
            return .tap(x:a/Double(width),y:b/Double(height))
        case "computer.drag","computer.hold":
            let button = (command["button"] ?? command["key"]) as? String
            guard button == "left" || (button == nil && command["type"] as? String == "computer.drag") else { throw invalid }
            let from = command["from"] as? [String:Any]
            guard let a = try axis(from?["x"],x,width), let b = try axis(from?["y"],y,height) else { throw invalid }
            let start = CGPoint(x:a,y:b)
            let end = command["to"] as? [String:Any] ?? command
            if end["x"] == nil && end["y"] == nil {
                dragStart = start; x = a; y = b
                return nil
            }
            dragStart = nil
            guard let c = try axis(end["x"],a,width), let d = try axis(end["y"],b,height) else { throw invalid }
            let action = try swipe(start,CGPoint(x:c,y:d))
            x = c; y = d
            return action
        case "computer.scroll":
            let dx = (command["dx"] ?? command["delta_x"]) as? Double ?? 0
            let vertical = (command["dy"] ?? command["delta_y"] ?? command["y"]) as? Double ?? 0
            guard dx.isFinite, vertical.isFinite else { throw invalid }
            if abs(dx) > abs(vertical) {
                let start = dx < 0 ? 0.8 : 0.2
                return .swipe(fromX:start,fromY:0.5,toX:1-start,toY:0.5,duration:0.35)
            }
            let dy = vertical
            // One bounded gesture per fresh screen. The list's content
            // displacement can differ from finger travel on iOS.
            guard dy != 0 else { throw invalid }
            let distance: Double
            switch abs(dy) {
            case ...3: distance = 0.08
            case ...12: distance = 0.25
            default: distance = 0.64
            }
            let start = 0.5 + (dy < 0 ? distance : -distance) / 2
            return .swipe(fromX:0.5,fromY:start,toX:0.5,toY:1-start,duration:distance < 0.4 ? 0.23 : 0.30)
        case "computer.hotkey":
            guard command["name"] as? String == "spotlight" else { throw invalid }
            // Spotlight gesture on the Home Screen.
            return .swipe(fromX:0.5,fromY:0.3,toX:0.5,toY:0.77,duration:0.3)
        case "computer.press":
            guard let value = command["character"] as? String, value.count == 1,
                  PhoneAction.typeText(value).inputValidationError == nil else { throw invalid }
            return .typeText(value)
        case "computer.text":
            guard !QuickLaunch.reserved(command) else { throw invalid }
            let action = PhoneAction.typeText(command["text"] as? String ?? "")
            guard action.inputValidationError == nil else { throw invalid }
            return action
        case "computer.release":
            defer { dragStart = nil }
            guard let start = dragStart, let x, let y else { return nil }
            return try swipe(start,CGPoint(x:x,y:y))
        default: throw invalid
        }
    }
}

// Keep the session alive while the target app changes orientation, the
// input service reattaches, or the display waits for a fresh frame.
enum GlideControlState: Equatable {
    case disconnected, paused, ready

    static func evaluate(sameDevice: Bool, channelOpen: Bool, background: Bool,
                         inputReady: Bool, freshFrame: Bool) -> Self {
        guard sameDevice, channelOpen else { return .disconnected }
        return background && inputReady && freshFrame ? .ready : .paused
    }
}

// A screenshot can still be in flight when a swipe ends. Require the prior
// capture to have arrived after lift, and allow the page animation to settle.
// Reject commands already queued against the old view, even in the same batch.
struct NavigationFeedback {
    private(set) var pending: Date?
    private var publishedAt = -Double.infinity

    private(set) var vertical = false

    private(set) var tap = false
    private(set) var target: CGPoint?

    mutating func began(at lift: Date, vertical: Bool = false, tap: Bool = false, target: CGPoint? = nil) {
        self.target = target
        self.tap = tap
        pending = lift
        self.vertical = vertical
    }

    func canSample(previous: Date, frame: Date) -> Bool {
        guard let pending else { return true }
        if vertical || (tap && target != nil) {
            return frame > previous && frame.timeIntervalSince(pending) >= 0.12
        }
        return ready(previous:previous,frame:frame)
    }

    func ready(previous: Date, frame: Date, switchChanged: Bool = false) -> Bool {
        guard let pending else { return true }
        if tap, target != nil, switchChanged, frame > previous, frame.timeIntervalSince(pending) >= 0.12 { return true }
        let minimum = tap ? 0.12 : (vertical ? 0.24 : 0.35)
        return previous > pending && frame > previous && frame.timeIntervalSince(pending) >= minimum
    }

    mutating func published(at time: Double) {
        guard pending != nil else { return }
        pending = nil
        vertical = false
        tap = false
        target = nil
        publishedAt = time
    }

    func accepts(arrival: Double, kind: String?) -> Bool {
        switch kind {
        case "computer.inspect", "computer.sleep", "computer.wait": return true
        default: return pending == nil && arrival >= publishedAt
        }
    }
}

// Local routing never forwards a supplied URL, shortcut name or arguments.
// Only a complete reserved command can select one of three fixed app links.
enum QuickLaunch: String, CaseIterable, Sendable {
    case clock = "f1", spotify = "f2", maps = "f3", routine = "f4"
    case settings = "app_settings", calculator = "app_calculator", safari = "app_safari"
    case notes = "app_notes", messages = "app_messages", phone = "app_phone", mail = "app_mail"
    case photos = "app_photos", camera = "app_camera", calendar = "app_calendar"
    case reminders = "app_reminders", music = "app_music", weather = "app_weather"
    case files = "app_files", appStore = "app_store", shortcuts = "app_shortcuts"
    case whatsapp = "app_whatsapp", youtube = "app_youtube", instagram = "app_instagram"
    case tiktok = "app_tiktok", telegram = "app_telegram", twitter = "app_twitter"
    case contacts = "app_contacts"
    case boomplay = "app_boomplay", audiomack = "app_audiomack", facebook = "app_facebook"
    case messenger = "app_messenger", snapchat = "app_snapchat", gmail = "app_gmail"
    case chrome = "app_chrome", netflix = "app_netflix", googleMaps = "app_googlemaps"
    case mpesa = "app_mpesa", airtel = "app_airtel", uber = "app_uber", bolt = "app_bolt"
    case capcut = "app_capcut", truecaller = "app_truecaller", threads = "app_threads"
    case linkedin = "app_linkedin", zoom = "app_zoom", google = "app_google"
    case shazam = "app_shazam", chatgpt = "app_chatgpt", boomplayLite = "app_boomplaylite"
    case waBusiness = "app_wabusiness", zenoMusic = "app_zenomusic", ytStudio = "app_ytstudio"
    case watch = "app_watch", wallet = "app_wallet", voiceMemos = "app_voicememos", tv = "app_tv"
    case translate = "app_translate", tips = "app_tips", testFlight = "app_testflight"
    case suno = "app_suno", subwaySurf = "app_subwaysurf", stocks = "app_stocks"
    case somaUlipo = "app_somaulipo", snippe = "app_snippe", smashFest = "app_smashfest"
    case simBanking = "app_simbanking", selcomPesa = "app_selcompesa", revenueCat = "app_revenuecat"
    case remote = "app_remote", rednote = "app_rednote", preview = "app_preview"
    case podcasts = "app_podcasts", playConsole = "app_playconsole", pinterest = "app_pinterest"
    case passwords = "app_passwords", notebook = "app_notebook", news = "app_news"
    case muse = "app_muse", mozartAI = "app_mozartai", measure = "app_measure"
    case magnifier = "app_magnifier", likee = "app_likee", kumo = "app_kumo"
    case journal = "app_journal", itunesStore = "app_itunesstore", inShot = "app_inshot"
    case homeApp = "app_homeapp", health = "app_health", googlePhotos = "app_googlephotos"
    case gemini = "app_gemini", games = "app_games", freeform = "app_freeform"
    case flow = "app_flow", fitness = "app_fitness", findMy = "app_findmy"
    case faceTime = "app_facetime", expoGo = "app_expogo", dseKiganjani = "app_dsekiganjani"
    case dreamina = "app_dreamina", demus = "app_demus", ascConnect = "app_ascconnect"
    case compass = "app_compass", books = "app_books", bongoStreaming = "app_bongostreaming"
    case blackHole = "app_blackhole", authenticator = "app_authenticator", apolloMusic = "app_apollomusic"
    case aliExpress = "app_aliexpress", adsManager = "app_adsmanager"

    var pairedTarget: UInt32? {
        switch self {
        case .clock: 1
        case .spotify: 2
        case .maps: 3
        case .settings: 4
        case .calculator: 5
        case .safari: 6
        case .notes: 7
        case .messages: 8
        case .phone: 9
        case .mail: 10
        case .photos: 11
        case .camera: 12
        case .calendar: 13
        case .reminders: 14
        case .music: 15
        case .weather: 16
        case .files: 17
        case .appStore: 18
        case .shortcuts: 19
        case .whatsapp: 20
        case .youtube: 21
        case .instagram: 22
        case .tiktok: 23
        case .telegram: 24
        case .twitter: 25
        case .contacts: 26
        case .boomplay: 27
        case .audiomack: 28
        case .facebook: 29
        case .messenger: 30
        case .snapchat: 31
        case .gmail: 32
        case .chrome: 33
        case .netflix: 34
        case .googleMaps: 35
        case .mpesa: 36
        case .airtel: 37
        case .uber: 38
        case .bolt: 39
        case .capcut: 40
        case .truecaller: 41
        case .threads: 42
        case .linkedin: 43
        case .zoom: 44
        case .google: 45
        case .shazam: 46
        case .chatgpt: 47
        case .boomplayLite: 48
        case .waBusiness: 49
        case .zenoMusic: 50
        case .ytStudio: 51
        case .watch: 52
        case .wallet: 53
        case .voiceMemos: 54
        case .tv: 55
        case .translate: 56
        case .tips: 57
        case .testFlight: 58
        case .suno: 59
        case .subwaySurf: 60
        case .stocks: 61
        case .somaUlipo: 62
        case .snippe: 63
        case .smashFest: 64
        case .simBanking: 65
        case .selcomPesa: 66
        case .revenueCat: 67
        case .remote: 68
        case .rednote: 69
        case .preview: 70
        case .podcasts: 71
        case .playConsole: 72
        case .pinterest: 73
        case .passwords: 74
        case .notebook: 75
        case .news: 76
        case .muse: 77
        case .mozartAI: 78
        case .measure: 79
        case .magnifier: 80
        case .likee: 81
        case .kumo: 82
        case .journal: 83
        case .itunesStore: 84
        case .inShot: 85
        case .homeApp: 86
        case .health: 87
        case .googlePhotos: 88
        case .gemini: 89
        case .games: 90
        case .freeform: 91
        case .flow: 92
        case .fitness: 93
        case .findMy: 94
        case .faceTime: 95
        case .expoGo: 96
        case .dseKiganjani: 97
        case .dreamina: 98
        case .demus: 99
        case .ascConnect: 100
        case .compass: 101
        case .books: 102
        case .bongoStreaming: 103
        case .blackHole: 104
        case .authenticator: 105
        case .apolloMusic: 106
        case .aliExpress: 107
        case .adsManager: 108
        case .routine: nil
        }
    }

    var displayName: String {
        switch self {
        case .clock: "Clock"
        case .spotify: "Spotify"
        case .maps: "Maps"
        case .settings: "Settings"
        case .calculator: "Calculator"
        case .safari: "Safari"
        case .notes: "Notes"
        case .messages: "Messages"
        case .phone: "Phone"
        case .mail: "Mail"
        case .photos: "Photos"
        case .camera: "Camera"
        case .calendar: "Calendar"
        case .reminders: "Reminders"
        case .music: "Music"
        case .weather: "Weather"
        case .files: "Files"
        case .appStore: "App Store"
        case .shortcuts: "Shortcuts"
        case .whatsapp: "WhatsApp"
        case .youtube: "YouTube"
        case .instagram: "Instagram"
        case .tiktok: "TikTok"
        case .telegram: "Telegram"
        case .twitter: "X"
        case .contacts: "Contacts"
        case .boomplay: "Boomplay"
        case .audiomack: "Audiomack"
        case .facebook: "Facebook"
        case .messenger: "Messenger"
        case .snapchat: "Snapchat"
        case .gmail: "Gmail"
        case .chrome: "Chrome"
        case .netflix: "Netflix"
        case .googleMaps: "Google Maps"
        case .mpesa: "M-Pesa"
        case .airtel: "My Airtel"
        case .uber: "Uber"
        case .bolt: "Bolt"
        case .capcut: "CapCut"
        case .truecaller: "Truecaller"
        case .threads: "Threads"
        case .linkedin: "LinkedIn"
        case .zoom: "Zoom"
        case .google: "Google"
        case .shazam: "Shazam"
        case .chatgpt: "ChatGPT"
        case .boomplayLite: "Boomplay Lite"
        case .waBusiness: "WA Business"
        case .zenoMusic: "ZenoMusic"
        case .ytStudio: "YT Studio"
        case .watch: "Watch"
        case .wallet: "Wallet"
        case .voiceMemos: "Voice Memos"
        case .tv: "TV"
        case .translate: "Translate"
        case .tips: "Tips"
        case .testFlight: "TestFlight"
        case .suno: "Suno"
        case .subwaySurf: "Subway Surf"
        case .stocks: "Stocks"
        case .somaUlipo: "Soma ulipo"
        case .snippe: "snippe"
        case .smashFest: "Smash Fest"
        case .simBanking: "SimBanking"
        case .selcomPesa: "Selcom Pesa"
        case .revenueCat: "RevenueCat"
        case .remote: "Remote"
        case .rednote: "rednote"
        case .preview: "Preview"
        case .podcasts: "Podcasts"
        case .playConsole: "Play Console"
        case .pinterest: "Pinterest"
        case .passwords: "Passwords"
        case .notebook: "Notebook"
        case .news: "News"
        case .muse: "Muse"
        case .mozartAI: "Mozart AI"
        case .measure: "Measure"
        case .magnifier: "Magnifier"
        case .likee: "Likee"
        case .kumo: "Kumo"
        case .journal: "Journal"
        case .itunesStore: "iTunes Store"
        case .inShot: "InShot"
        case .homeApp: "Home"
        case .health: "Health"
        case .googlePhotos: "Google Photos"
        case .gemini: "Gemini"
        case .games: "Games"
        case .freeform: "Freeform"
        case .flow: "Flow"
        case .fitness: "Fitness"
        case .findMy: "Find My"
        case .faceTime: "FaceTime"
        case .expoGo: "Expo Go"
        case .dseKiganjani: "DSE Kiganjani"
        case .dreamina: "Dreamina AI"
        case .demus: "Demus"
        case .ascConnect: "Connect"
        case .compass: "Compass"
        case .books: "Books"
        case .bongoStreaming: "Bongo Streaming"
        case .blackHole: "BlackHole"
        case .authenticator: "Authenticator"
        case .apolloMusic: "Apollo Music"
        case .aliExpress: "AliExpress"
        case .adsManager: "Ads Manager"
        case .routine: "Skydive Alarms"
        }
    }

    static func matchAppName(_ raw: String) -> Self? {
        let cleaned = raw.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .replacingOccurrences(of: "apple ", with: "")
            .replacingOccurrences(of: "the ", with: "")
            .replacingOccurrences(of: " app", with: "")
        switch cleaned {
        case "clock", "alarm", "alarms", "timer", "stopwatch": return .clock
        case "spotify": return .spotify
        case "maps", "map": return .maps
        case "settings", "setting", "preferences": return .settings
        case "calculator", "calc": return .calculator
        case "safari", "browser": return .safari
        case "notes", "note": return .notes
        case "messages", "message", "imessage", "sms", "texts": return .messages
        case "phone", "calls", "dialer": return .phone
        case "mail", "email", "emails": return .mail
        case "photos", "photo", "gallery": return .photos
        case "camera": return .camera
        case "calendar": return .calendar
        case "reminders", "reminder": return .reminders
        case "music": return .music
        case "weather": return .weather
        case "files", "file": return .files
        case "app store", "appstore": return .appStore
        case "shortcuts", "shortcut": return .shortcuts
        case "whatsapp", "whats app": return .whatsapp
        case "youtube", "you tube": return .youtube
        case "instagram", "ig", "insta": return .instagram
        case "tiktok", "tik tok": return .tiktok
        case "telegram": return .telegram
        case "x", "twitter": return .twitter
        case "contacts", "contact", "address book": return .contacts
        case "boomplay", "boom play", "bomplay", "boomplay music": return .boomplay
        case "boomplay lite", "boom play lite": return .boomplayLite
        case "audiomack", "audio mack": return .audiomack
        case "facebook", "fb": return .facebook
        case "messenger", "facebook messenger": return .messenger
        case "snapchat", "snap chat", "snap": return .snapchat
        case "gmail", "g mail", "google mail": return .gmail
        case "chrome", "google chrome": return .chrome
        case "netflix": return .netflix
        case "google maps", "google map": return .googleMaps
        case "m-pesa", "mpesa", "m pesa", "em pesa": return .mpesa
        case "airtel", "my airtel", "airtel money": return .airtel
        case "uber": return .uber
        case "bolt": return .bolt
        case "capcut", "cap cut": return .capcut
        case "truecaller", "true caller": return .truecaller
        case "threads": return .threads
        case "linkedin", "linked in": return .linkedin
        case "zoom": return .zoom
        case "google": return .google
        case "shazam": return .shazam
        case "chatgpt", "chat gpt", "chat g p t": return .chatgpt
        case "wa business", "whatsapp business", "whats app business", "business whatsapp": return .waBusiness
        case "zenomusic", "zeno music", "zeno": return .zenoMusic
        case "yt studio", "youtube studio", "you tube studio": return .ytStudio
        case "watch": return .watch
        case "wallet": return .wallet
        case "voice memos", "voice memo", "recorder", "voice recorder": return .voiceMemos
        case "tv", "apple tv": return .tv
        case "translate", "translator": return .translate
        case "tips": return .tips
        case "testflight", "test flight": return .testFlight
        case "suno", "suno ai": return .suno
        case "subway surf", "subway surfers", "subway": return .subwaySurf
        case "stocks", "stock": return .stocks
        case "soma ulipo", "soma": return .somaUlipo
        case "snippe", "snipe": return .snippe
        case "smash fest": return .smashFest
        case "simbanking", "sim banking", "crdb", "crdb bank": return .simBanking
        case "selcom pesa", "selcom": return .selcomPesa
        case "revenuecat", "revenue cat": return .revenueCat
        case "remote": return .remote
        case "rednote", "red note": return .rednote
        case "preview": return .preview
        case "podcasts", "podcast": return .podcasts
        case "play console", "google play console": return .playConsole
        case "pinterest": return .pinterest
        case "passwords", "password": return .passwords
        case "notebook", "notebook lm", "notebooklm": return .notebook
        case "news": return .news
        case "muse": return .muse
        case "mozart ai", "mozart": return .mozartAI
        case "measure": return .measure
        case "magnifier": return .magnifier
        case "likee": return .likee
        case "kumo": return .kumo
        case "journal": return .journal
        case "itunes store", "itunes": return .itunesStore
        case "inshot", "in shot": return .inShot
        case "home app", "apple home": return .homeApp
        case "health": return .health
        case "google photos", "google photo": return .googlePhotos
        case "gemini": return .gemini
        case "games", "apple games": return .games
        case "freeform": return .freeform
        case "flow": return .flow
        case "fitness": return .fitness
        case "find my", "findmy", "find my iphone": return .findMy
        case "facetime", "face time": return .faceTime
        case "expo go", "expo": return .expoGo
        case "dse kiganjani", "dse", "kiganjani": return .dseKiganjani
        case "dreamina ai", "dreamina": return .dreamina
        case "demus": return .demus
        case "connect", "app store connect": return .ascConnect
        case "compass": return .compass
        case "books", "apple books": return .books
        case "bongo streaming", "bongo": return .bongoStreaming
        case "blackhole", "black hole": return .blackHole
        case "authenticator", "google authenticator": return .authenticator
        case "apollo music", "apollo": return .apolloMusic
        case "aliexpress", "ali express": return .aliExpress
        case "ads manager", "meta ads", "facebook ads": return .adsManager
        default: return nil
        }
    }
    static let routineURL = URL(string:"shortcuts://run-shortcut?name=Skydive%20Alarms")!

    static func reserved(_ command: [String:Any]) -> Bool {
        command["type"] as? String == "computer.text" &&
            (command["text"] as? String)?.lowercased().hasPrefix("[[skydive:") == true
    }

    static func parse(_ command: [String:Any]) -> Self? {
        if reserved(command) {
            guard command["modifiers"] == nil || (command["modifiers"] as? [Any])?.isEmpty == true else { return nil }
            switch command["text"] as? String {
            case "[[skydive:clock]]": return .clock
            case "[[skydive:spotify]]": return .spotify
            case "[[skydive:maps]]": return .maps
            default: return nil
            }
        }
        guard command["type"] as? String == "computer.press",
              command["modifiers"] == nil || (command["modifiers"] as? [Any])?.isEmpty == true,
              command["character"] == nil, command["keys"] == nil,
              (command["count"] as? Int ?? 1) == 1,
              let key = command["key"] as? String else { return nil }
        return Self(rawValue:key.lowercased())
    }

    func permitted(disabled: Bool, routineEnabled: Bool, outside: Bool, attempted: Set<Self>) -> Bool {
        guard !disabled, !attempted.contains(self) else { return false }
        return self != .routine || (routineEnabled && !outside)
    }
}
