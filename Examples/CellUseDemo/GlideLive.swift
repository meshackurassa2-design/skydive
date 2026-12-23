import AVFoundation
import UIKit
import UserNotifications
import CellUse
import CellUseRuntime
import DeviceHubClient
import DeviceHubCore
import DeviceHubMedia
import Foundation
@preconcurrency import WebRTC

private struct IncomingEvent: Sendable {
    let data: Data
    let arrival: Double
}

private struct IncomingFeedback: Sendable {
    let feedback: FastFeedback
    let arrival: Double
}

private final class Events: NSObject, RTCDataChannelDelegate {
    let stream: AsyncStream<IncomingEvent>
    let feedbackStream: AsyncStream<IncomingFeedback>
    private let sink: AsyncStream<IncomingEvent>.Continuation
    private let feedbackSink: AsyncStream<IncomingFeedback>.Continuation
    override init() {
        (stream,sink) = AsyncStream.makeStream(of:IncomingEvent.self,bufferingPolicy:.bufferingOldest(128))
        (feedbackStream,feedbackSink) = AsyncStream.makeStream(of:IncomingFeedback.self,bufferingPolicy:.bufferingOldest(256))
        super.init()
    }
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.readyState == .closed {
            sink.finish()
            feedbackSink.finish()
        }
    }
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let arrival = ProcessInfo.processInfo.systemUptime
        if let fast = ReplyPipeline.extractFastFeedback(from:buffer.data) {
            if case .ignore = fast { return }
            if case .dropped = feedbackSink.yield(IncomingFeedback(feedback:fast,arrival:arrival)) {
                if case .inkBatch = fast {
                    if case .dropped = sink.yield(IncomingEvent(data:buffer.data,arrival:arrival)) { sink.finish() }
                }
            }
            return
        }
        if case .dropped = sink.yield(IncomingEvent(data:buffer.data,arrival:arrival)) { sink.finish() }
    }
    func finish() {
        sink.finish()
        feedbackSink.finish()
    }
}

@MainActor @Observable final class GlideLive {
    private static let ssl: Void = { RTCInitializeSSL() }()
    @ObservationIgnored private var capture: SkydiveAudio?
    @ObservationIgnored private var callFactory: RTCPeerConnectionFactory?
    private(set) var active = false
    private(set) var connected = false
    private(set) var message = ""
    private(set) var note: SessionNote?
    private var lastHelp: (text:String, time:Double)?
    private var lastServerReplyAt = -Double.infinity
    private var noteExpiry: Task<Void,Never>?
    private var acceptingNotesSince = Double.infinity

    private func display(_ next: SessionNote?, arrival: Double? = nil) {
        guard streaming else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if ReplyPipeline.shouldIgnoreDisplay(
            incoming:next,
            current:note,
            isLocal:arrival == nil,
            sinceLastServerReply:now - lastServerReplyAt
        ) { return }
        if let next, next.kind == .help, arrival == nil {
            if let lastHelp, lastHelp.text == next.text, now - lastHelp.time < 15 { return }
            lastHelp = (next.text,now)
        }
        guard note != next || arrival != nil else { return }
        let start = ProcessInfo.processInfo.systemUptime
        noteExpiry?.cancel()
        note = next
        if let next, next.needsAlert, arrival != nil {
            lastServerReplyAt = start
        }
        var islandRequested: Bool?
        if let next {
            let hidePreview = UserDefaults.standard.bool(forKey:"replies.private")
            let preview = next.islandPreview(hidden:hidePreview)
            if next.needsAlert {
                let requested = activity.requestReply(preview,hidden:hidePreview)
                islandRequested = requested
                if !requested && leftApp {
                    deliverFallbackNotification(preview,hidden:hidePreview)
                }
            } else {
                activity.update(.feedback(preview))
            }
        } else {
            activity.update(audioReady ? .sharing : .ready)
        }
        diagnostics.record(.feedback,.processed,since:start,arrival:arrival,
            notice:next.flatMap { GlideReport.Notice(rawValue:$0.kind.rawValue) } ?? .cleared,
            islandRequested:islandRequested)
        guard let next else { return }
        let lifetime: Int = switch next.kind {
        case .reply: 24
        case .done, .help: 18
        case .progress: 5
        }
        noteExpiry = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(lifetime)) } catch { return }
            self?.display(nil)
        }
    }

    private func deliverFallbackNotification(_ preview: SessionNote, hidden: Bool) {
        let title = SessionActivity.alertTitle(for:preview.kind,hidden:hidden)
        let body = hidden ? "Open Skydive to read the reply." : preview.text
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            let status = settings.authorizationStatus
            guard status == .authorized || status == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.interruptionLevel = .active
            let request = UNNotificationRequest(
                identifier:"skydive-reply-\(UUID().uuidString)",
                content:content,
                trigger:nil
            )
            try? await center.add(request)
        }
    }

    private func clearNotes() {
        lastHelp = nil
        lastServerReplyAt = -Double.infinity
        acceptingNotesSince = .infinity
        noteExpiry?.cancel()
        noteExpiry = nil
        note = nil
    }
    private(set) var issue: ControlIssue? {
        didSet { activity.setIssue(issue) }
    }
    private(set) var inputs = 0
    @ObservationIgnored private let activity = SessionActivity()
    private var run: Task<Void,Never>?
    private var pump: Task<Void,Never>?
    private var feedbackPump: Task<Void,Never>?
    private var heartbeat: Task<Void,Never>?
    private var audioMonitor: Task<Void,Never>?
    private(set) var audioReady = false
    private(set) var quietInput = false
    private weak var frameModel: ProbeModel?
    private var peer: RTCPeerConnection?
    private var channel: RTCDataChannel?
    private var events: Events?
    private var cursor = GlideCursor(width:720,height:1560)
    private var receipts: [String:[String:Any]] = [:]
    @ObservationIgnored let diagnostics = GlideDiagnostics()
    @ObservationIgnored private let frameGate = SignalGate()
    @ObservationIgnored private var audioObserver: NSObjectProtocol?
    private var failure: GlideReport.End = .connectionFailed
    private var origin = 0.0
    private var frameTime = Date.distantPast
    private var lastAction = Date.distantPast
    private var checking = false
    private var generation = UUID()
    private var device: DeviceSession?
    private var originalSize = CGSize.zero
    @ObservationIgnored private let launcher = PairedLauncher()
    private var failedLaunches = Set<QuickLaunch>()
    private var leftApp = false
    private var shareAfter = Date.distantFuture

    private(set) var paused = false
    private(set) var failedInputs = 0
    private var transition = UUID()
    private var microphone: RTCAudioTrack?
    private var contactTimeout: Task<Void,Never>?
    private var scrollInFlight = false
    private var feedback = NavigationFeedback()
    private var contactStart = 0.0
    private var lastMovement = 0.0
    private var touching = false

    private func cancelContact() {
        contactTimeout?.cancel()
        contactTimeout = nil
        guard touching || cursor.dragStart != nil else { return }
        cursor = GlideCursor(width:cursor.width,height:cursor.height)
        transition = UUID()
        frameGate.signal()
        if touching, let device { Task { try? await device.command(.releaseAllInput) } }
        touching = false
    }

    private func resetTouchTimeout() {
        contactTimeout?.cancel()
        contactTimeout = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(6)) } catch { return }
            self?.cancelContact()
        }
    }


    private weak var usageAccount: GlideAccount?
    @ObservationIgnored private var localMode = false
    @ObservationIgnored private var voiceListener: OfflineVoiceListener?
    @ObservationIgnored private let replySpeaker = ReplySpeaker()
    /// A WhatsApp message typed and waiting for the user to say "send".
    @ObservationIgnored private var pendingSend: (name: String, text: String, at: Date)?
    /// A WhatsApp chat opened and waiting for the user to dictate the message.
    @ObservationIgnored private var pendingCompose: (name: String, at: Date)?
    /// A sensitive tap (payment, booking confirmation, delete) waiting for voice confirmation.
    @ObservationIgnored private var pendingConfirm: (x: Double, y: Double, label: String, at: Date)?
    @ObservationIgnored private var actionWorker: Task<Void,Never>?
    private var armed = false
    var streaming: Bool { connected && armed }

    private(set) var needsUnmute = false

    func resumeFromButton(_ model: ProbeModel) {
        guard paused else { return }
        if needsUnmute {
            do { try AVAudioApplication.shared.setInputMuted(false) }
            catch { message = "Couldn’t unmute Skydive."; return }
        }
        resume(model)
    }

    func resume(_ model: ProbeModel) {
        guard connected, !leftApp, !armed, !model.backgrounded,
              let device, model.session?.id == device.id else { return }
        transition = UUID()
        needsUnmute = false
        paused = false
        armed = true
        shareAfter = Date()
        frameTime = .distantPast
        if localMode {
            do {
                try Self.activateAudio()
                guard let capture else { audioFailed(); return }
                let cfg = SkydiveEngineConfig.shared
                let vc = VoiceCorrections.shared
                let wantClips = vc.aiTranscribeEnabled && (cfg.mode == .gemini || cfg.mode == .groq) && !cfg.activeAPIKey.isEmpty
                try voiceListener?.start(
                    meterAudio: capture,
                    offlineOnly: cfg.mode == .offline,
                    locale: vc.selectedLocale,
                    captureClips: wantClips
                )
            } catch {
                audioFailed()
                return
            }
            diagnostics.sharing(true)
            acceptingNotesSince = ProcessInfo.processInfo.systemUptime
            issue = nil
            audioReady = true
            quietInput = false
            message = "What would you like to do?"
            activity.ensureActive()
            activity.update(.sharing)
            if let capture { activity.follow(capture) }
            return
        }
        do {
            if AVAudioSession.sharedInstance().category == .record { try PhoneMic.activate() }
            else { try Self.activateAudio() }
        } catch { audioFailed(); return }
        microphone?.isEnabled = true
        guard capture?.startCapture() == true else {
            recordInput()
            audioFailed()
            return
        }
        diagnostics.sharing(true)
        acceptingNotesSince = ProcessInfo.processInfo.systemUptime
        issue = nil
        activity.ensureActive()
        activity.update(.ready)
        if let capture { activity.follow(capture) }
        monitorAudio()
    }

    private func recordInput() {
        guard let capture else { return }
        let session = AVAudioSession.sharedInstance()
        diagnostics.route(muted:AVAudioApplication.shared.isInputMuted,
                          builtIn:session.currentRoute.inputs.contains { $0.portType == .builtInMic },
                          recordingOnly:session.category == .record, signal:capture.hasSignal)
        diagnostics.input(frames:Int(capture.inputFrames), forwarded:Int(capture.deliveredFrames),
                          signal:capture.hasSignal, status:capture.lastStatus)
    }

    private func monitorAudio() {
        audioMonitor?.cancel()
        audioReady = false
        quietInput = false
        message = "Starting the microphone…"
        guard let pc = peer else { return }
        audioMonitor = Task {
            var health = AudioHealth(now:ProcessInfo.processInfo.systemUptime)
            while !Task.isCancelled && streaming {
                do { try await Task.sleep(for:.milliseconds(audioReady ? 500 : (quietInput ? 400 : 125))) } catch { return }
                guard !Task.isCancelled, streaming, peer === pc else { return }
                let counters: MediaCounters = await withCheckedContinuation { reply in
                    pc.statistics { report in
                        var sample = MediaCounters()
                        for stat in report.statistics.values {
                            sample.include(type:stat.type,values:stat.values)
                        }
                        reply.resume(returning:sample)
                    }
                }
                guard !Task.isCancelled, streaming, peer === pc else { return }
                recordInput()
                if AVAudioApplication.shared.isInputMuted {
                    pause()
                    issue = .muted
                    needsUnmute = true
                    message = "Skydive’s microphone is muted."
                    return
                }
                diagnostics.media(audio:counters.audioPackets,video:counters.videoPackets,
                                  seconds:counters.sampledSeconds,energy:counters.energy)
                var measured = counters
                measured.rawSignal = capture?.hasSignal
                measured.deliveredFrames = capture?.deliveredFrames
                switch health.update(measured,now:ProcessInfo.processInfo.systemUptime) {
                case .pending: break
                case .flowing:
                    if !audioReady {
                        diagnostics.firstSound()
                        audioReady = true
                        if note == nil { activity.update(.sharing) }
                        quietInput = false
                        message = "What would you like to do?"
                    }
                case .quiet:
                    if !quietInput {
                        audioReady = false
                        quietInput = true
                        message = "Try Voice Memos with Skydive closed. If that’s silent too, restart your iPhone."
                    }
                case .noVideo:
                    stop("Your screen wasn’t sending. Start a new session to retry.", .connectionFailed)
                    return
                case .restart:
                    audioReady = false
                    quietInput = false
                    diagnostics.restartedAudio()
                    message = "Reconnecting the microphone…"
                    microphone?.isEnabled = false
                    capture?.stopCapture()
                    do {
                        try await Task.sleep(for:.milliseconds(250))
                        guard !Task.isCancelled, streaming, peer === pc else { return }
                        try AVAudioSession.sharedInstance().setActive(false)
                        try PhoneMic.activate(alternate:true)
                        microphone?.isEnabled = true
                        guard capture?.startCapture() == true else {
                            recordInput()
                            audioFailed()
                            return
                        }
                    } catch {
                        guard !Task.isCancelled, streaming, peer === pc else { return }
                        audioFailed()
                        return
                    }
                case .stalled:
                    audioFailed()
                    return
                }
            }
        }
    }

    private func audioFailed() {
        stop("The microphone stopped sending audio. Start a new session to retry.", .connectionFailed)
    }

    func pause() {
        guard streaming else { return }
        actionWorker?.cancel(); actionWorker = nil
        replySpeaker.stop()
        voiceListener?.stop()
        launcher.cancelLaunch()
        transition = UUID()
        cancelContact()
        armed = false
        paused = true
        frameGate.signal()
        shareAfter = .distantFuture
        frameTime = .distantPast
        audioMonitor?.cancel(); audioMonitor = nil; audioReady = false
        microphone?.isEnabled = false
        capture?.stopCapture()
        recordInput()
        try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
        diagnostics.sharing(false)
        clearNotes()
        issue = nil
        activity.update(.paused)
        message = "Your screen and microphone are off."
    }

    func background(_ value: Bool) {
        guard active, leftApp != value else { return }
        cancelContact()
        leftApp = value
        activity.setBackgrounded(value)
        guard connected else {
            if value { stop("Stay in Skydive while the session connects.", .setupInterrupted) }
            return
        }
        transition = UUID()
        frameGate.signal()
        frameTime = .distantPast
        cursor = GlideCursor(width:cursor.width,height:cursor.height)
        if armed { shareAfter = Date().addingTimeInterval(0.25) }
    }

    func stop(_ reason: String = "Session ended.", _ end: GlideReport.End = .stopped) {
        guard active else { return }
        actionWorker?.cancel(); actionWorker = nil
        replySpeaker.stop()
        voiceListener?.stop(); voiceListener = nil
        Task { await LocalLlamaActor.shared.unload() }
        localMode = false
        launcher.cancelLaunch()
        if let audioObserver { NotificationCenter.default.removeObserver(audioObserver) }
        audioObserver = nil
        cancelContact()
        recordInput()
        capture?.stopCapture()
        clearNotes()
        let failureIssue: ControlIssue? = switch end {
        case .phoneDisconnected: .disconnected
        case .channelClosed, .serviceEnded, .serviceError: .service
        case .confirmation: .confirmation
        default: nil
        }
        activity.end(issue:failureIssue)
        issue = nil
        diagnostics.finish(end)
        if let usageAccount { diagnostics.measureEnd(usageAccount) }
        needsUnmute = false
        active = false; connected = false; generation = UUID()
        armed = false; paused = false
        audioMonitor?.cancel(); audioMonitor = nil; audioReady = false
        microphone?.isEnabled = false; microphone = nil
        transition = UUID()
        frameGate.signal()
        frameModel?.liveFrameSignal?.finish()
        frameModel?.liveFrameSignal = nil
        if let model = frameModel, let id = device?.id {
            // Stop local capture too. Leave the paired VPN available.
            Task { @MainActor in
                guard !self.active, model.session?.id == id, !model.closing else { return }
                await model.stop()
            }
        }
        frameModel = nil
        heartbeat?.cancel(); heartbeat = nil
        feedbackPump?.cancel(); feedbackPump = nil
        run?.cancel(); pump?.cancel(); run = nil; pump = nil
        events?.finish(); events = nil
        channel?.delegate = nil; channel?.close(); channel = nil
        peer?.close(); peer = nil; device = nil
        callFactory = nil
        capture = nil
        try? AVAudioSession.sharedInstance().setPreferredInput(nil)
        try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
        message = end == .stopped || end == .hangup ? "" : reason
    }

    func start(_ model: ProbeModel, _ account: GlideAccount, meter: Task<AccountUsage?,Never>, tappedAt: Double) {
        guard !active, model.canArmControlDemo, let session = model.session,
              let frame = model.latestFrame, frame.image.height > frame.image.width else {
            message = "Connect your iPhone in portrait first."; return
        }
        active = true; message = "Connecting…"; device = session
        frameModel = model
        origin = ProcessInfo.processInfo.systemUptime
        failedInputs = 0; frameTime = .distantPast; lastAction = .distantPast
        failedLaunches.removeAll()
        leftApp = false; checking = false; inputs = 0; receipts.removeAll()
        originalSize = CGSize(width:frame.image.width,height:frame.image.height)
        cursor = GlideCursor(width:720,height:2*Int((360*originalSize.height/originalSize.width).rounded()))
        let id = generation
        feedback = NavigationFeedback()
        diagnostics.start(at:origin,tappedAt:tappedAt)
        usageAccount = account
        diagnostics.measureStart(meter)
        failure = .connectionFailed
        audioObserver = NotificationCenter.default.addObserver(forName:AVAudioSession.interruptionNotification,
            object:AVAudioSession.sharedInstance(),queue:.main) { [weak self] note in
            guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  type == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in
                guard let self, self.generation == id else { return }
                self.diagnostics.interruption()
                if self.streaming {
                    self.pause()
                    self.issue = .interrupted
                    self.message = ControlIssue.interrupted.hint
                }
            }
        }
        let useLocalPipeline = SkydiveEngineConfig.shared.mode != .chatgpt
        localMode = useLocalPipeline
        run = Task {
            do {
                if useLocalPipeline {
                    guard await OfflineVoiceListener.requestPermission() else {
                        throw GlideError("Allow Microphone and Speech Recognition in iPhone Settings.")
                    }
                    try Task.checkCancellation()
                    try await connectLocal(model)
                } else {
                    guard await AVAudioApplication.requestRecordPermission() else {
                        throw GlideError("Allow microphone access in Settings.")
                    }
                    try Task.checkCancellation()
                    try await connect(model,account)
                }
            } catch { if generation == id { stop(error.localizedDescription, failure) } }
        }
    }

    private func connectLocal(_ model: ProbeModel) async throws {
        try Self.activateAudio()
        let io = SkydiveAudio()
        capture = io
        let listener = OfflineVoiceListener()
        listener.onUtterance = { [weak self, weak model] rawSpoken, wavData in
            guard let self, let model else { return }
            Task { @MainActor [weak self, weak model] in
                guard let self, let model, self.streaming else { return }
                let cfg = SkydiveEngineConfig.shared
                let vc = VoiceCorrections.shared
                var text = rawSpoken
                let localCorrected = vc.apply(to: rawSpoken)
                let alreadyClearCommand =
                    MessageIntent.parse(localCorrected) != nil ||
                    SearchPlayIntent.parse(localCorrected) != nil ||
                    FastPathPlanner.parseDirectSteps(localCorrected) != nil
                // Skip the extra transcribe round-trip when Apple Speech already nailed a clear direct command!
                let isSwahiliLocale = vc.localePreset == .swTZ || vc.localePreset == .swKE
                let needAITranscribe = vc.aiTranscribeEnabled && (!alreadyClearCommand || isSwahiliLocale)
                if needAITranscribe, let wavData, (cfg.mode == .gemini || cfg.mode == .groq) {
                    if let better = await AudioTranscriber.transcribe(wavData: wavData, mode: cfg.mode, apiKey: cfg.activeAPIKey) {
                        text = better
                    }
                }
                let corrected = vc.apply(to: text)
                if corrected != rawSpoken {
                    AgentStepLog.shared.record(step: "heard", detail: "“\(rawSpoken)” → “\(corrected)”")
                }
                switch WakeWord.filter(corrected) {
                case .command(let command):
                    self.handleLocalUtterance(command, model: model)
                case .armed:
                    self.publishReply("Yes?", kind: .reply)
                case .ignored:
                    // Probably a video, music or someone else talking — not a command.
                    break
                }
            }
        }
        voiceListener = listener
        activity.setBackgrounded(leftApp)
        activity.start()
        diagnostics.connected()
        connected = true
        resume(model)

        while !Task.isCancelled && active {
            try await Task.sleep(for: .milliseconds(250), clock: .continuous)
            guard !Task.isCancelled, active else { return }
            if device == nil || model.session?.id != device?.id {
                stop("Phone control disconnected.", .phoneDisconnected)
                return
            }
            if streaming && AVAudioApplication.shared.isInputMuted {
                pause()
                issue = .muted
                needsUnmute = true
                message = "Skydive’s microphone is muted."
            }
        }
    }

    private func publishReply(_ text: String, kind: SessionNote.Kind = .reply) {
        guard let noteItem = SessionNote(kind, text) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        display(noteItem, arrival: now)
        if kind != .progress {
            ReplyInbox.shared.receive(SavedReply(id: UUID(), date: Date(), note: noteItem))
        }
        if kind != .progress, let listener = voiceListener, ReplySpeaker.enabled {
            // Mute the mic while speaking so Skydive doesn't hear its own voice.
            listener.setMuted(true)
            replySpeaker.speak(noteItem.text) { [weak listener] in
                listener?.setMuted(false)
            }
        }
    }

    private func waitForFreshLocalFrame(_ model: ProbeModel, after cutoff: Date = .distantPast) async -> RemoteDisplayFrame? {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(2200))
        while ContinuousClock.now < deadline && !Task.isCancelled {
            if let f = model.latestFrame,
               f.metadata.orientation == .portrait,
               f.metadata.receivedAt > cutoff,
               -f.metadata.receivedAt.timeIntervalSinceNow <= 2.2 {
                return f
            }
            try? await Task.sleep(for: .milliseconds(60), clock: .continuous)
        }
        return model.latestFrame
    }

    private func ensureOutsideSkydiveIfNeeded(_ model: ProbeModel) async throws {
        guard !leftApp || !model.backgrounded else { return }
        guard let device, model.session?.id == device.id else {
            throw GlideError("Phone control unavailable.")
        }
        try await device.command(.buttonTap(.home))
        inputs += 1
        lastAction = Date()
        activity.performedAction()
        try await Task.sleep(for: .milliseconds(650), clock: .continuous)
    }

    private func deliverLocalAction(_ action: PhoneAction, model: ProbeModel) async throws {
        try await ensureOutsideSkydiveIfNeeded(model)
        guard let device, model.session?.id == device.id, model.inputReady else {
            throw GlideError("Touch control unavailable.")
        }
        let size = originalSize
        try await PhoneInputDelivery.deliver(
            action,
            settleVertical: true,
            contextIsValid: {
                self.streaming && model.inputReady && model.session?.id == device.id
            },
            send: { event in
                try await device.command(CellUseRuntime.nativeCommand(event, width: Int(size.width), height: Int(size.height)))
            },
            sleep: { delay in
                try await Task.sleep(for: .seconds(delay * 0.8), clock: .continuous)
            }
        )
        inputs += 1
        lastAction = Date()
        activity.performedAction()
    }

    private func executeLocalStep(_ step: PlannedStep, model: ProbeModel) async throws -> String {
        try Task.checkCancellation()
        guard streaming, let device, model.session?.id == device.id else {
            throw GlideError("Session paused.")
        }

        switch step {
        case .stopSession:
            stop("Session ended.", .hangup)
            return "stopped"

        case .home:
            try await device.command(.buttonTap(.home))
            inputs += 1
            lastAction = Date()
            activity.performedAction()
            try await Task.sleep(for: .milliseconds(550), clock: .continuous)
            return "home"

        case .openKnownApp(let app):
            let sessionID = generation
            if !UserDefaults.standard.bool(forKey: "launch.disabled") {
                let (opened, _) = try await launcher.openApp(app) {
                    self.streaming && self.generation == sessionID && model.session?.id == device.id
                }
                if opened {
                    inputs += 1
                    lastAction = Date()
                    activity.performedAction()
                    try await Task.sleep(for: .milliseconds(650), clock: .continuous)
                    return "open(\(app.displayName))"
                }
            }
            return try await executeLocalStep(.openSpotlightApp(app.displayName), model: model)

        case .openSpotlightApp(let name):
            try await device.command(.buttonTap(.home))
            try await Task.sleep(for: .milliseconds(600), clock: .continuous)
            try await deliverLocalAction(.swipe(fromX: 0.5, fromY: 0.30, toX: 0.5, toY: 0.76, duration: 0.28), model: model)
            try await Task.sleep(for: .milliseconds(550), clock: .continuous)
            let safeName = String(name.unicodeScalars.filter { $0.isASCII && $0.value >= 32 }.prefix(28))
            if !safeName.isEmpty {
                try await deliverLocalAction(.typeText(safeName), model: model)
                try await Task.sleep(for: .milliseconds(900), clock: .continuous)
                let typedAt = Date()
                let target = safeName.lowercased()
                if let frame = await waitForFreshLocalFrame(model) {
                    let els = await ScreenOCRScanner.scan(frame.image)
                    // 1) The keyboard's Go/Open key launches Spotlight's top hit (most reliable).
                    let labelHit = Self.spotlightLabel(target, in: els)
                    if let key = els.last(where: {
                        $0.y > 0.55 && ["go", "open", "search", "return"].contains($0.text.lowercased())
                    }) {
                        try await deliverLocalAction(.tap(x: key.x, y: key.y), model: model)
                    } else if let hit = labelHit {
                        // 2) Otherwise tap the app's label (exact name first), skipping the search field.
                        try await deliverLocalAction(.tap(x: hit.x, y: hit.y), model: model)
                    } else {
                        // 3) Fall back to the Return key position.
                        try await deliverLocalAction(.tap(x: 0.88, y: 0.90), model: model)
                    }
                    try await Task.sleep(for: .milliseconds(900), clock: .continuous)
                    // Verify: if the keyboard is still showing, we're still in Spotlight — tap the top result.
                    if let after = await waitForFreshLocalFrame(model, after: typedAt) {
                        let now = await ScreenOCRScanner.scan(after.image)
                        let keyboardVisible = now.contains { $0.y > 0.6 && ["space", "go", "return", "search"].contains($0.text.lowercased()) }
                        if keyboardVisible,
                           let hit = now.filter({ $0.y > 0.08 && $0.y < 0.7 && $0.text.lowercased() == target }).sorted(by: { $0.y < $1.y }).last {
                            try await deliverLocalAction(.tap(x: hit.x, y: hit.y), model: model)
                            try await Task.sleep(for: .milliseconds(700), clock: .continuous)
                        }
                    }
                }
            }
            lastAction = Date()
            return "spotlight(\(name))"

        case .tapLabel(let query):
            try await ensureOutsideSkydiveIfNeeded(model)
            for attempt in 0..<3 {
                try Task.checkCancellation()
                let cutoff = attempt == 0 ? Date.distantPast : lastAction
                guard let frame = await waitForFreshLocalFrame(model, after: cutoff) else { break }
                let elements = await ScreenOCRScanner.scan(frame.image)
                if let match = ScreenOCRScanner.bestMatch(for: query, in: elements) {
                    try await deliverLocalAction(.tap(x: match.x, y: match.y), model: model)
                    try await Task.sleep(for: .milliseconds(450), clock: .continuous)
                    return "tap(\(match.text))"
                }
                if attempt < 2 {
                    try await deliverLocalAction(.swipe(fromX: 0.5, fromY: 0.72, toX: 0.5, toY: 0.34, duration: 0.32), model: model)
                    try await Task.sleep(for: .milliseconds(480), clock: .continuous)
                }
            }
            publishReply("Couldn’t find “\(query)” on this screen.", kind: .help)
            return "miss(\(query))"

        case .tapPoint(let x, let y):
            try await deliverLocalAction(.tap(x: x, y: y), model: model)
            try await Task.sleep(for: .milliseconds(450), clock: .continuous)
            return String(format: "tap(%.2f,%.2f)", x, y)

        case .typeText(let raw):
            let normalizedText = raw
                .replacingOccurrences(of: "’", with: "'")
                .replacingOccurrences(of: "‘", with: "'")
                .replacingOccurrences(of: "“", with: "\"")
                .replacingOccurrences(of: "”", with: "\"")
                .replacingOccurrences(of: "…", with: "...")
            let ascii = String(normalizedText.unicodeScalars.filter { $0.isASCII && $0.value >= 32 }.prefix(160))
            guard !ascii.isEmpty else {
                publishReply("Only printable English/ASCII characters can be typed directly.", kind: .help)
                return "skip_type"
            }
            var idx = ascii.startIndex
            while idx < ascii.endIndex {
                let end = ascii.index(idx, offsetBy: 30, limitedBy: ascii.endIndex) ?? ascii.endIndex
                let chunk = String(ascii[idx..<end])
                try await deliverLocalAction(.typeText(chunk), model: model)
                idx = end
            }
            try await Task.sleep(for: .milliseconds(300), clock: .continuous)
            return "type(\(ascii))"

        case .pressEnter:
            try await ensureOutsideSkydiveIfNeeded(model)
            if let frame = await waitForFreshLocalFrame(model) {
                let els = await ScreenOCRScanner.scan(frame.image)
                if let key = els.last(where: {
                    $0.y > 0.72 && ["search", "go", "return", "done", "send", "join"].contains($0.text.lowercased())
                }) {
                    try await deliverLocalAction(.tap(x: key.x, y: key.y), model: model)
                    return "key(\(key.text))"
                }
            }
            try await deliverLocalAction(.tap(x: 0.88, y: 0.90), model: model)
            return "enter"

        case .scrollDown(let dist):
            let start = min(0.84, 0.5 + dist / 2)
            let end = max(0.16, 0.5 - dist / 2)
            try await deliverLocalAction(.swipe(fromX: 0.5, fromY: start, toX: 0.5, toY: end, duration: 0.32), model: model)
            try await Task.sleep(for: .milliseconds(450), clock: .continuous)
            return "scroll_down"

        case .scrollUp(let dist):
            let start = max(0.18, 0.5 - dist / 2)
            let end = min(0.84, 0.5 + dist / 2)
            try await deliverLocalAction(.swipe(fromX: 0.5, fromY: start, toX: 0.5, toY: end, duration: 0.32), model: model)
            try await Task.sleep(for: .milliseconds(450), clock: .continuous)
            return "scroll_up"

        case .swipeLeft:
            try await deliverLocalAction(.swipe(fromX: 0.84, fromY: 0.5, toX: 0.16, toY: 0.5, duration: 0.28), model: model)
            try await Task.sleep(for: .milliseconds(420), clock: .continuous)
            return "swipe_left"

        case .swipeRight:
            try await deliverLocalAction(.swipe(fromX: 0.16, fromY: 0.5, toX: 0.84, toY: 0.5, duration: 0.28), model: model)
            try await Task.sleep(for: .milliseconds(420), clock: .continuous)
            return "swipe_right"

        case .goBack:
            try await deliverLocalAction(.swipe(fromX: 0.04, fromY: 0.5, toX: 0.72, toY: 0.5, duration: 0.28), model: model)
            try await Task.sleep(for: .milliseconds(450), clock: .continuous)
            return "back"

        case .waitSeconds(let s):
            try await Task.sleep(for: .seconds(min(3, max(0.1, s))), clock: .continuous)
            return "wait"

        case .readScreen:
            guard let frame = await waitForFreshLocalFrame(model) else {
                publishReply("Couldn’t read the current screen.", kind: .help)
                return "read_fail"
            }
            let els = await ScreenOCRScanner.scan(frame.image)
            let summary = els.prefix(8).map(\.text).joined(separator: " · ")
            publishReply(summary.isEmpty ? "No readable text found on screen." : summary, kind: .reply)
            return "read_screen"

        case .remember(let key, let value):
            AgentStepLog.shared.record(step: "remember", detail: "\(key) = \(value)")
            return "remember(\(key)=\(value))"

        case .fillProfile(let field):
            guard let value = UserProfileVault.shared.value(for: field) else {
                publishReply("No \(field) saved yet. Add it in Settings → My Profile & Memory.", kind: .help)
                return "profile_missing(\(field))"
            }
            return try await executeLocalStep(.typeText(value), model: model)

        case .reply(let text):
            let isHelp = text.lowercased().hasPrefix("[help]")
            let cleaned = isHelp ? String(text.dropFirst(6)).trimmingCharacters(in: .whitespaces) : text
            publishReply(cleaned, kind: isHelp ? .help : .reply)
            return "reply"
        }
    }

    // MARK: - WhatsApp messaging

    /// Picks the Spotlight result label for an app, skipping the search field itself.
    private static func spotlightLabel(_ target: String, in els: [ScreenElement]) -> ScreenElement? {
        let candidates = els.filter { $0.y > 0.08 && $0.y < 0.92 && $0.text.lowercased().contains(target) }
        let exact = candidates.filter { $0.text.lowercased() == target }
        if exact.count > 1 {
            // One of them is the search field; prefer the one nearest the top (Top Hit / Suggestions).
            return exact.sorted { $0.y < $1.y }.first
        }
        return exact.first ?? candidates.sorted { $0.y < $1.y }.first
    }

    private static func pickContactMatch(
        candidates: [ScreenElement],
        target: String,
        firstToken: String
    ) -> ScreenElement? {
        let sorted = candidates.sorted { $0.y < $1.y }
        if let exact = sorted.first(where: { $0.text.lowercased() == target }) {
            return exact
        }
        if let prefix = sorted.first(where: { $0.text.lowercased().hasPrefix(target) }) {
            return prefix
        }
        if let contains = sorted.first(where: { $0.text.lowercased().contains(target) }) {
            return contains
        }
        if firstToken.count >= 3,
           let tokPrefix = sorted.first(where: { $0.text.lowercased().hasPrefix(firstToken) }) {
            return tokPrefix
        }
        if firstToken.count >= 4,
           let tokContains = sorted.first(where: { $0.text.lowercased().contains(firstToken) }) {
            return tokContains
        }
        return nil
    }

    /// Handles "confirm" / "send" / "cancel" for safety pauses and WhatsApp messages,
    /// or the dictated text after a chat opens.
    private func handlePendingMessage(_ spoken: String, model: ProbeModel) async throws -> Bool {
        if let confirm = pendingConfirm {
            pendingConfirm = nil
            guard Date().timeIntervalSince(confirm.at) < 90 else { return false }
            if MessageIntent.isConfirm(spoken) {
                try await deliverLocalAction(.tap(x: confirm.x, y: confirm.y), model: model)
                AgentStepLog.shared.record(step: "confirm_tap", detail: confirm.label, changed: true)
                publishReply("Confirmed \(confirm.label).", kind: .done)
                return true
            }
            if MessageIntent.isCancel(spoken) {
                AgentStepLog.shared.record(step: "confirm_cancel", detail: confirm.label)
                publishReply("Okay, cancelled \(confirm.label).", kind: .reply)
                return true
            }
            return false
        }
        if let pending = pendingSend {
            pendingSend = nil
            guard Date().timeIntervalSince(pending.at) < 90 else { return false }
            if MessageIntent.isConfirm(spoken) {
                try await tapWhatsAppSend(typed: pending.text, model: model)
                publishReply("Sent to \(pending.name).", kind: .done)
                return true
            }
            if MessageIntent.isCancel(spoken) {
                publishReply("Okay, I didn’t send it. The text is still in the box.", kind: .reply)
                return true
            }
            return false
        }
        if let compose = pendingCompose {
            pendingCompose = nil
            guard Date().timeIntervalSince(compose.at) < 90 else { return false }
            if MessageIntent.isCancel(spoken) {
                publishReply("Okay.", kind: .reply)
                return true
            }
            // A real command ("open YouTube") is not message text.
            if FastPathPlanner.parseDirectSteps(spoken) != nil || MessageIntent.parse(spoken) != nil { return false }
            try await composeWhatsApp(spoken, to: compose.name, model: model)
            return true
        }
        return false
    }

    /// Opens WhatsApp (or WA Business), finds the contact through search and opens the chat.
    private func runWhatsAppMessage(_ intent: MessageIntent, model: ProbeModel) async throws {
        let app: QuickLaunch = intent.business ? .waBusiness : .whatsapp
        publishReply("Opening \(app.displayName)…", kind: .progress)
        _ = try await executeLocalStep(.openKnownApp(app), model: model)
        try await Task.sleep(for: .milliseconds(1100), clock: .continuous)

        guard var frame = await waitForFreshLocalFrame(model, after: lastAction) else {
            publishReply("\(app.displayName) didn’t open.", kind: .help)
            return
        }
        var els = await ScreenOCRScanner.scan(frame.image)

        // If a chat is already open, go back to the chat list via the Chats tab or Back.
        if !els.contains(where: { $0.y < 0.45 && $0.text.lowercased().contains("search") }) {
            if let tab = els.last(where: { $0.y > 0.82 && $0.text.lowercased().contains("chat") }) {
                try await deliverLocalAction(.tap(x: tab.x, y: tab.y), model: model)
            } else {
                _ = try await executeLocalStep(.goBack, model: model)
            }
            try await Task.sleep(for: .milliseconds(750), clock: .continuous)
            if let f = await waitForFreshLocalFrame(model, after: lastAction) {
                frame = f
                els = await ScreenOCRScanner.scan(frame.image)
            }
        }

        // Tap the search bar right of center so we never hit the Meta AI circle on the left.
        if let search = els.first(where: { $0.y < 0.48 && $0.text.lowercased().contains("search") }) {
            try await deliverLocalAction(.tap(x: max(0.50, search.x), y: search.y), model: model)
        } else {
            // Pull down slightly on the chat list to reveal the Search bar and retry once.
            try await deliverLocalAction(.swipe(fromX: 0.5, fromY: 0.30, toX: 0.5, toY: 0.58, duration: 0.25), model: model)
            try await Task.sleep(for: .milliseconds(550), clock: .continuous)
            if let f2 = await waitForFreshLocalFrame(model, after: lastAction) {
                let e2 = await ScreenOCRScanner.scan(f2.image)
                if let s2 = e2.first(where: { $0.y < 0.48 && $0.text.lowercased().contains("search") }) {
                    try await deliverLocalAction(.tap(x: max(0.50, s2.x), y: s2.y), model: model)
                } else {
                    publishReply("I couldn’t find \(app.displayName)’s search bar.", kind: .help)
                    return
                }
            } else {
                publishReply("I couldn’t find \(app.displayName)’s search bar.", kind: .help)
                return
            }
        }

        publishReply("Searching \(intent.name)…", kind: .progress)
        try await Task.sleep(for: .milliseconds(850), clock: .continuous)
        _ = try await executeLocalStep(.typeText(intent.name), model: model)
        let typedAt = Date()
        try await Task.sleep(for: .milliseconds(1500), clock: .continuous)

        guard let results = await waitForFreshLocalFrame(model, after: typedAt) else {
            publishReply("\(app.displayName) search didn’t load.", kind: .help)
            return
        }
        let found = await ScreenOCRScanner.scan(results.image)
        let target = intent.name.lowercased()
        let firstToken = target.split(separator: " ").first.map(String.init) ?? target
        let headers: Set<String> = ["chats", "contacts", "messages", "other contacts", "meta ai", "cancel", "search", "ask meta ai", "frequently contacted"]

        // Skip the top search input bar itself and any Meta AI suggestion rows.
        let searchBoxY = found.filter {
            let t = $0.text.lowercased()
            return $0.y < 0.16 && (t == target || t.contains("search") || t.contains("ask meta"))
        }.map(\.y).max() ?? 0.11

        let candidates = found.filter { el in
            let t = el.text.lowercased()
            guard el.y > searchBoxY + 0.025 && el.y < 0.88 else { return false }
            guard !headers.contains(t), !t.contains("meta ai"), !t.contains("ask meta") else { return false }
            guard t != "cancel" else { return false }
            return true
        }

        let hit = Self.pickContactMatch(candidates: candidates, target: target, firstToken: firstToken)

        guard let hit else {
            publishReply("I couldn’t find \(intent.name) in \(app.displayName).", kind: .help)
            return
        }
        let contactName = hit.text
        publishReply("Opening \(contactName)…", kind: .progress)
        try await deliverLocalAction(.tap(x: hit.x, y: hit.y), model: model)
        try await Task.sleep(for: .milliseconds(1100), clock: .continuous)

        if let text = intent.text {
            try await composeWhatsApp(text, to: contactName, model: model)
        } else {
            pendingCompose = (contactName, Date())
            publishReply("\(contactName)’s chat is open. What should I say?", kind: .reply)
        }
    }

    /// Types the message into the open chat and asks for confirmation before sending.
    private func composeWhatsApp(_ text: String, to name: String, model: ProbeModel) async throws {
        var boxX = 0.45
        var boxY = 0.915
        if let frame = await waitForFreshLocalFrame(model) {
            let els = await ScreenOCRScanner.scan(frame.image)
            if let field = els.last(where: { $0.y > 0.80 && ($0.text.lowercased().contains("message") || $0.text.lowercased().contains("type")) }) {
                boxX = field.x
                boxY = field.y
            }
        }
        try await deliverLocalAction(.tap(x: boxX, y: boxY), model: model)
        try await Task.sleep(for: .milliseconds(750), clock: .continuous)
        _ = try await executeLocalStep(.typeText(text), model: model)
        pendingSend = (name, text, Date())
        publishReply("Ready for \(name): “\(String(text.prefix(80)))”. Say “send” to send it, or “cancel”.", kind: .reply)
    }

    /// Opens an app (if requested), searches for `query`, and taps the top matching result to open/play it.
    private func runSearchAndOpen(_ intent: SearchPlayIntent, model: ProbeModel) async throws {
        if let appName = intent.appName {
            publishReply("Opening \(appName)…", kind: .progress)
            if let known = QuickLaunch.matchAppName(appName) {
                _ = try await executeLocalStep(.openKnownApp(known), model: model)
            } else {
                _ = try await executeLocalStep(.openSpotlightApp(appName), model: model)
            }
            try await Task.sleep(for: .milliseconds(1200), clock: .continuous)
        }

        publishReply("Searching \(intent.query)…", kind: .progress)
        var frame = await waitForFreshLocalFrame(model, after: lastAction)
        var els = frame != nil ? await ScreenOCRScanner.scan(frame!.image) : []

        // Try to locate the app's search bar, search tab, or search button via OCR.
        let searchTriggers = ["search", "find", "artists, songs", "what do you want", "discover", "ask "]
        if let bar = els.first(where: { el in
            let t = el.text.lowercased()
            return searchTriggers.contains(where: { t.contains($0) }) && el.y > 0.05 && el.y < 0.96
        }) {
            try await deliverLocalAction(.tap(x: max(0.45, bar.x), y: bar.y), model: model)
            try await Task.sleep(for: .milliseconds(750), clock: .continuous)
            // If we tapped a bottom Search tab (like Spotify/Boomplay), tap the search bar at the top next.
            if bar.y > 0.80, let f2 = await waitForFreshLocalFrame(model, after: lastAction) {
                let e2 = await ScreenOCRScanner.scan(f2.image)
                if let topBar = e2.first(where: { el in
                    let t = el.text.lowercased()
                    return el.y < 0.25 && (t.contains("search") || t.contains("artist") || t.contains("song") || t.contains("find") || t.contains("what do"))
                }) {
                    try await deliverLocalAction(.tap(x: max(0.45, topBar.x), y: topBar.y), model: model)
                    try await Task.sleep(for: .milliseconds(650), clock: .continuous)
                }
            }
        } else if let appName = intent.appName?.lowercased(), appName.contains("youtube") {
            // YouTube top-right magnifying glass icon
            try await deliverLocalAction(.tap(x: 0.79, y: 0.085), model: model)
            try await Task.sleep(for: .milliseconds(750), clock: .continuous)
        } else if let appName = intent.appName?.lowercased(),
                  appName.contains("boomplay") || appName.contains("spotify") || appName.contains("audiomack") || appName.contains("music") {
            // Music apps commonly place Search on the bottom tab bar or top-right icon.
            try await deliverLocalAction(.tap(x: 0.42, y: 0.93), model: model)
            try await Task.sleep(for: .milliseconds(750), clock: .continuous)
            try await deliverLocalAction(.tap(x: 0.45, y: 0.11), model: model)
            try await Task.sleep(for: .milliseconds(650), clock: .continuous)
        }

        _ = try await executeLocalStep(.typeText(intent.query), model: model)
        try await Task.sleep(for: .milliseconds(450), clock: .continuous)
        _ = try await executeLocalStep(.pressEnter, model: model)
        let searchedAt = Date()
        try await Task.sleep(for: .milliseconds(1600), clock: .continuous)

        // Read the results screen and tap the top matching result to open/play it.
        guard let resultFrame = await waitForFreshLocalFrame(model, after: searchedAt) else {
            publishReply("Searched for \(intent.query).", kind: .done)
            return
        }
        frame = resultFrame
        els = await ScreenOCRScanner.scan(resultFrame.image)
        let q = intent.query.lowercased()
        let firstWord = q.split(separator: " ").first.map(String.init) ?? q
        let skip: Set<String> = ["all", "songs", "song", "albums", "artists", "videos", "playlists", "top", "search", "cancel", "home", "library", "explore", "filter", "recent", "history"]

        let resultCandidates = els.filter { el in
            let t = el.text.lowercased()
            guard el.y > 0.19 && el.y < 0.86 else { return false }
            guard !skip.contains(t), t.count >= 2 else { return false }
            return true
        }

        if let best = resultCandidates.first(where: { $0.text.lowercased().contains(q) })
            ?? resultCandidates.first(where: { firstWord.count >= 3 && $0.text.lowercased().contains(firstWord) }) {
            publishReply("Opening \(best.text)…", kind: .progress)
            try await deliverLocalAction(.tap(x: best.x, y: best.y), model: model)
            try await Task.sleep(for: .milliseconds(700), clock: .continuous)
            publishReply(intent.isPlay ? "Playing \(best.text)." : "Opened \(best.text).", kind: .done)
            return
        }

        // Fall back to the AI Vision brain if OCR didn't see an obvious match.
        let cfg = SkydiveEngineConfig.shared
        if cfg.mode != .offline {
            let (nextStep, isDone) = try await BrainInference.decideNextStep(
                goal: intent.isPlay ? "Tap the best matching song or video for \(intent.query) to play it" : "Tap the best matching result for \(intent.query) to open it",
                history: ["searched(\(intent.query))"],
                cgImage: resultFrame.image,
                elements: els,
                mode: cfg.mode,
                baseURL: cfg.activeBaseURL,
                modelName: cfg.activeModelName,
                apiKey: cfg.activeAPIKey,
                localModelPath: nil
            )
            if !isDone, let nextStep {
                _ = try await executeLocalStep(nextStep, model: model)
                return
            }
        }
        publishReply("Searched \(intent.query), couldn’t pick a result.", kind: .help)
    }

    /// The send arrow sits at the right end of the row that contains the typed text.
    private func tapWhatsAppSend(typed: String, model: ProbeModel) async throws {
        let probe = String(typed.prefix(14)).lowercased()
        var rowY = 0.56
        if let frame = await waitForFreshLocalFrame(model) {
            let els = await ScreenOCRScanner.scan(frame.image)
            if let row = els.filter({ $0.y > 0.3 && $0.text.lowercased().contains(probe) }).max(by: { $0.y < $1.y }) {
                rowY = row.y
            } else if let space = els.first(where: { $0.text.lowercased() == "space" }) {
                // Fallback: input bar is just above the keyboard.
                rowY = max(0.3, space.y - 0.30)
            }
        }
        try await deliverLocalAction(.tap(x: 0.93, y: rowY), model: model)
        try await Task.sleep(for: .milliseconds(500), clock: .continuous)
    }

    private func handleLocalUtterance(_ spoken: String, model: ProbeModel) {
        guard streaming else { return }
        actionWorker?.cancel()
        actionWorker = Task { @MainActor [weak self] in
            guard let self, self.streaming else { return }
            self.publishReply("“\(String(spoken.prefix(46)))”", kind: .progress)
            do {
                if try await self.handlePendingMessage(spoken, model: model) { return }
                if let savedMsg = UserProfileVault.shared.handleRememberCommand(spoken) {
                    AgentStepLog.shared.record(step: "memory", detail: savedMsg)
                    self.publishReply(savedMsg, kind: .done)
                    return
                }
                if let aliasMsg = VoiceCorrections.shared.handleTeachCommand(spoken) {
                    AgentStepLog.shared.record(step: "voice_alias", detail: aliasMsg)
                    self.publishReply(aliasMsg, kind: .done)
                    return
                }
                if let coachReq = ScreenCoach.parse(spoken, defaultLanguage: UserProfileVault.shared.preferredLanguage) {
                    let cfg = SkydiveEngineConfig.shared
                    let shot = await self.waitForFreshLocalFrame(model)?.image
                    let answer = await ScreenCoach.run(
                        coachReq,
                        cgImage: shot,
                        mode: cfg.mode,
                        baseURL: cfg.activeBaseURL,
                        modelName: cfg.activeModelName,
                        apiKey: cfg.activeAPIKey
                    )
                    AgentStepLog.shared.record(step: "coach", detail: String(answer.prefix(120)))
                    self.publishReply(answer, kind: .reply)
                    return
                }
                if let fillField = Self.matchQuickFillCommand(spoken) {
                    _ = try await self.executeLocalStep(.fillProfile(fillField), model: model)
                    return
                }
                if let intent = MessageIntent.parse(spoken) {
                    try await self.runWhatsAppMessage(intent, model: model)
                    return
                }
                if let playIntent = SearchPlayIntent.parse(spoken) {
                    try await self.runSearchAndOpen(playIntent, model: model)
                    return
                }
                if let directSteps = FastPathPlanner.parseDirectSteps(spoken) {
                    for step in directSteps {
                        try Task.checkCancellation()
                        _ = try await self.executeLocalStep(step, model: model)
                    }
                    return
                }

                // Multi-step AI Brain execution (Offline Qwen GGUF or Gemini / Groq / xAI Grok / OpenRouter / Custom)
                let cfg = SkydiveEngineConfig.shared
                var localPath: String? = nil
                if cfg.mode == .offline {
                    let offlineStore = OfflineModelStore.shared
                    offlineStore.refreshState()
                    localPath = offlineStore.isDownloaded ? offlineStore.modelURL.path : nil
                }

                // If the user is still inside Skydive and named a known app in their natural sentence, open it first
                if !self.leftApp {
                    let lower = spoken.lowercased()
                    // Whole-word match, longest name first ("Google Maps" before "Google"; never "x" inside "next").
                    let words = " " + lower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ") + " "
                    if let matchedApp = QuickLaunch.allCases
                        .filter({ $0 != .routine && $0.displayName.count > 1 })
                        .sorted(by: { $0.displayName.count > $1.displayName.count })
                        .first(where: { app in
                            let name = app.displayName.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
                            return words.contains(" " + name + " ")
                        }) {
                        _ = try await self.executeLocalStep(.openKnownApp(matchedApp), model: model)
                    } else if lower.contains("open ") || lower.contains("tap ") || lower.contains("scroll") {
                        _ = try await self.executeLocalStep(.home, model: model)
                    }
                }

                var history: [String] = []
                var scratchpad = TaskScratchpad()
                let profileSummary = UserProfileVault.shared.promptSummary()
                let maxSteps = cfg.mode == .offline ? 6 : 20
                for stepIndex in 0..<maxSteps {
                    try Task.checkCancellation()
                    guard self.streaming else { return }
                    let cutoff = history.isEmpty ? Date.distantPast : self.lastAction
                    guard let frame = await self.waitForFreshLocalFrame(model, after: cutoff) else {
                        self.publishReply("Waiting for a fresh screen image.", kind: .help)
                        return
                    }
                    let elements = await ScreenOCRScanner.scan(frame.image)
                    let beforeFP = ScreenFingerprint.of(elements)
                    let (nextStep, isDone) = try await BrainInference.decideNextStep(
                        goal: spoken,
                        history: history,
                        cgImage: frame.image,
                        elements: elements,
                        mode: cfg.mode,
                        baseURL: cfg.activeBaseURL,
                        modelName: cfg.activeModelName,
                        apiKey: cfg.activeAPIKey,
                        localModelPath: localPath,
                        scratchpad: scratchpad.summary,
                        profileSummary: profileSummary
                    )
                    try Task.checkCancellation()
                    if isDone {
                        AgentStepLog.shared.record(step: "done", detail: "Goal finished after \(stepIndex) steps")
                        return
                    }
                    guard let nextStep else { return }

                    if case .remember(let k, let v) = nextStep {
                        scratchpad.set(k, value: v)
                        history.append("remember(\(k)=\(v))")
                        AgentStepLog.shared.record(step: "remember", detail: "\(k) = \(v)")
                        continue
                    }

                    // Mandatory Safety Pause before payments, booking confirmations, or deletes.
                    if case .tapPoint(let tx, let ty) = nextStep,
                       let risky = SafetyGate.riskyLabel(atX: tx, y: ty, in: elements) {
                        self.pendingConfirm = (tx, ty, risky, Date())
                        AgentStepLog.shared.record(step: "safety_pause", detail: risky)
                        self.publishReply("Safety pause: tap “\(risky)”? Say “confirm” to proceed, or “cancel”.", kind: .help)
                        return
                    }

                    let tag = try await self.executeLocalStep(nextStep, model: model)
                    if case .reply = nextStep {
                        AgentStepLog.shared.record(step: "reply", detail: tag)
                        return
                    }
                    if case .stopSession = nextStep { return }

                    // Self-healing verification: did the screen actually change after this step?
                    var changed: Bool? = nil
                    if let afterFrame = await self.waitForFreshLocalFrame(model, after: self.lastAction) {
                        let afterEls = await ScreenOCRScanner.scan(afterFrame.image)
                        let afterFP = ScreenFingerprint.of(afterEls)
                        changed = (afterFP != beforeFP)
                    }
                    AgentStepLog.shared.record(step: "step \(stepIndex + 1)", detail: tag, changed: changed)
                    history.append(changed == false ? "\(tag)[NO_CHANGE]" : tag)
                }
                self.publishReply("Reached max steps (\(maxSteps)). Say what to do next.", kind: .help)
            } catch is CancellationError {
                return
            } catch {
                AgentStepLog.shared.record(step: "error", detail: error.localizedDescription)
                self.publishReply(error.localizedDescription, kind: .help)
            }
        }
    }

    private static func matchQuickFillCommand(_ spoken: String) -> String? {
        let low = spoken.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let prefixes = ["fill my ", "type my ", "enter my ", "put my ", "use my "]
        guard let prefix = prefixes.first(where: { low.hasPrefix($0) }) else { return nil }
        let rest = String(low.dropFirst(prefix.count))
        for field in ["email", "phone", "number", "name", "full name", "home", "home address", "work", "work address", "office", "city"] {
            if rest == field || rest.hasPrefix(field + " ") { return field }
        }
        return nil
    }

    private static func activateAudio() throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playAndRecord,mode:.default,options:[.defaultToSpeaker,.allowBluetoothHFP,.mixWithOthers])
        try? audio.setPreferredSampleRate(48000)
        try? audio.setPreferredIOBufferDuration(0.01)
        try? audio.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try audio.setActive(true)
    }

    private func connect(_ model: ProbeModel, _ account: GlideAccount) async throws {
        try Self.activateAudio()
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        _ = Self.ssl
        let io = SkydiveAudio()
        capture = io
        let factory = RTCPeerConnectionFactory(encoderFactory:RTCDefaultVideoEncoderFactory(),
            decoderFactory:RTCDefaultVideoDecoderFactory(),audioDevice:io)
        callFactory = factory
        let constraints = RTCMediaConstraints(mandatoryConstraints:nil,optionalConstraints:nil)
        guard let pc = factory.peerConnection(with:config,constraints:constraints,delegate:nil) else {
            throw GlideError("WebRTC could not start.")
        }
        peer = pc
        let mic = factory.audioTrack(withTrackId:"mic")
        let source = factory.videoSource(forScreenCast:true)
        let capturer = RTCVideoCapturer(delegate:source)
        let video = factory.videoTrack(with:source,trackId:"screen")
        let send = RTCRtpTransceiverInit()
        send.direction = .sendOnly
        mic.isEnabled = false
        microphone = mic
        guard pc.add(mic,streamIds:["glide"]) != nil else { throw GlideError("Microphone track unavailable.") }
        guard let screen = pc.addTransceiver(with:video,init:send) else { throw GlideError("Screen track unavailable.") }
        let dc = RTCDataChannelConfiguration()
        dc.isNegotiated = true; dc.channelId = 0; dc.isOrdered = true
        guard let data = pc.dataChannel(forLabel:"",configuration:dc) else { throw GlideError("No command channel.") }
        let listener = Events()
        events = listener; channel = data; data.delegate = listener
        let offer = try await pc.offer(for:constraints)
        try Task.checkCancellation()
        try await pc.setLocalDescription(offer)
        for _ in 0..<150 where pc.iceGatheringState != .complete { try await Task.sleep(for:.milliseconds(20)) }
        try Task.checkCancellation()
        let answer = try await account.answer(pc.localDescription?.sdp ?? offer.sdp,width:cursor.width,height:cursor.height,pairedLaunchAvailable:skydive_launch_available())
        try Task.checkCancellation()
        try await pc.setRemoteDescription(RTCSessionDescription(type:.answer,sdp:answer))
        for _ in 0..<750 where data.readyState != .open { try await Task.sleep(for:.milliseconds(20)) }
        try Task.checkCancellation()
        guard data.readyState == .open else { throw GlideError("Could not open Skydive’s command channel.") }
        let parameters = screen.sender.parameters
        parameters.degradationPreference = NSNumber(value:RTCDegradationPreference.maintainResolution.rawValue)
        screen.sender.parameters = parameters
        activity.setBackgrounded(leftApp)
        activity.start()
        diagnostics.connected()
        connected = true
        resume(model)
        try Task.checkCancellation()
        let renderer = SkydiveRenderer(width:cursor.width,height:cursor.height)
        let (signals,signal) = AsyncStream<Void>.makeStream(bufferingPolicy:.bufferingNewest(1))
        model.liveFrameSignal = signal
        // Also check for disconnection or a stalled stream without new frames.
        // Wake faster while waiting for a post-action screenshot so responses arrive sooner.
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                signal.yield(())
                let fast = self.map { $0.feedback.pending != nil || Date() <= $0.shareAfter } ?? false
                do { try await Task.sleep(for:fast ? .milliseconds(50) : .milliseconds(150),clock:.continuous) } catch { return }
            }
        }
        pump = Task {
            var processed = Date.distantPast
            var pacing = ScreenPacing()
            var wait = ControlWait()
            for await _ in signals {
                guard !Task.isCancelled else { return }
                let frame = model.latestFrame
                let state = GlideControlState.evaluate(
                    sameDevice: device != nil && model.session?.id == device?.id,
                    channelOpen: data.readyState == .open,
                    background: streaming && leftApp == model.backgrounded && Date() > shareAfter,
                    inputReady: model.inputReady,
                    freshFrame: frame.map { valid($0) && $0.metadata.receivedAt > shareAfter } ?? false)
                if streaming && leftApp == model.backgrounded && Date() > shareAfter {
                    let reason: ControlIssue?
                    if quietInput { reason = .silent }
                    else if checking { reason = .safety }
                    else if let frame, frame.metadata.orientation != .portrait { reason = .orientation }
                    else if !model.inputReady { reason = .touch }
                    else if state == .paused { reason = .screen }
                    else { reason = nil }
                    let currentIssue = wait.update(reason,now:ProcessInfo.processInfo.systemUptime)
                    if currentIssue != issue { issue = currentIssue }
                } else { wait = ControlWait() }
                // App transitions and the deliberate post-input hold aren't capture stalls.
                diagnostics.tick(unavailable:state == .paused && streaming && Date() > shareAfter &&
                                 leftApp == model.backgrounded && (frame == nil || frame.map(valid) == false))
                switch state {
                case .disconnected:
                    stop(data.readyState == .open ? "Phone control disconnected." : "Live channel closed.",
                         data.readyState == .open ? .phoneDisconnected : .channelClosed)
                    return
                case .paused:
                    // A late frame must not erase the cursor between down and up.
                    if !model.inputReady || (frame != nil && frame?.metadata.orientation != .portrait) {
                        cancelContact()
                        if frameTime != .distantPast {
                            transition = UUID()
                            frameGate.signal()
                            cursor = GlideCursor(width:cursor.width,height:cursor.height)
                        }
                    }
                    frameTime = .distantPast
                case .ready:
                    guard let f = frame, f.metadata.receivedAt > processed else { continue }
                    let stamp = f.metadata.receivedAt
                    let prior = model.previousFrameTime
                    guard !scrollInFlight, feedback.canSample(previous:prior,frame:stamp) else { continue }
                    let urgent = feedback.pending != nil || touching || frameTime <= max(lastAction,shareAfter)
                    guard pacing.shouldRender(stamp,urgent:urgent) else { continue }
                    let started = ProcessInfo.processInfo.systemUptime
                    let before = transition
                    // Always submit the first new frame after input, during a drag,
                    // or after one second of an unchanged screen.
                    let compare = feedback.pending == nil && !touching && frameTime > max(lastAction,shareAfter)
                        && stamp.timeIntervalSince(frameTime) < 1
                    let pending = feedback.pending
                    let scroll = feedback.vertical ? pending : nil
                    let result = await renderer.prepare(f.image,time:stamp,compareWith:compare ? frameTime : nil,
                                                        scrollEnded:scroll,tapTarget:feedback.target,reference:frameTime)
                    guard !Task.isCancelled, before == transition, streaming,
                          leftApp == model.backgrounded, stamp > shareAfter,
                          model.inputReady, model.session?.id == device?.id,
                          data.readyState == .open, valid(f), model.latestFrame.map(valid) == true else { continue }
                    guard !scrollInFlight, pending == feedback.pending, let result, feedback.ready(previous:prior,frame:stamp,switchChanged:result.switchChanged) else { continue }
                    pacing.rendered(duplicate:result.duplicate)
                    if result.moving {
                        processed = stamp
                        diagnostics.render(since:started,skipped:true,moving:true)
                        continue
                    }
                    if result.duplicate && frameTime > lastAction && !touching {
                        processed = stamp
                        diagnostics.render(since:started,skipped:true)
                        continue
                    }
                    let pixel = result.buffer
                    processed = stamp
                    diagnostics.render(since:started,skipped:false,settleLimit:result.settleLimitReached)
                    let rtc = RTCVideoFrame(buffer:RTCCVPixelBuffer(pixelBuffer:pixel),rotation:._0,
                        timeStampNs:Int64(ProcessInfo.processInfo.systemUptime*1e9))
                    source.capturer(capturer,didCapture:rtc)
                    if let lift = feedback.pending {
                        if feedback.tap { diagnostics.tapFrame(delay:Date().timeIntervalSince(lift)) }
                        else { diagnostics.navigationFrame(delay:Date().timeIntervalSince(lift)) }
                        feedback.published(at:ProcessInfo.processInfo.systemUptime)
                    }
                    frameTime = stamp
                    frameGate.signal()
                    diagnostics.frame(age:-frameTime.timeIntervalSinceNow)
                }
            }
        }
        feedbackPump = Task(priority:.userInitiated) { [weak self] in
            for await item in listener.feedbackStream {
                guard !Task.isCancelled, let self else { return }
                self.receiveFastFeedback(item.feedback,arrival:item.arrival)
            }
        }
        for await bytes in listener.stream {
            try Task.checkCancellation()
            try await receive(bytes.data,model,arrival:bytes.arrival)
        }
        try Task.checkCancellation()
        stop("Channel closed.", .channelClosed)
    }

    private func receiveFastFeedback(_ feedback: FastFeedback, arrival: Double) {
        guard active else { return }
        switch feedback {
        case .ignore: return
        case .label(let progress):
            if !checking, arrival >= acceptingNotesSince { display(progress,arrival:arrival) }
        case .inkBatch(let commands):
            diagnostics.batch()
            var results = [[String:Any]]()
            var batchReply: SessionNote?
            func flushReply() {
                guard let reply = batchReply else { return }
                batchReply = nil
                display(reply,arrival:arrival)
                ReplyInbox.shared.receive(SavedReply(id:UUID(),date:Date(),note:reply))
            }
            defer { flushReply() }
            let allowed = streaming && arrival >= acceptingNotesSince
            for (index,cmd) in commands.enumerated() {
                if let result = receipts[cmd.id] { results.append(result); continue }
                let began = ProcessInfo.processInfo.systemUptime
                let handled = allowed && (cmd.note != nil || cmd.isClear)
                if handled {
                    if let reply = cmd.note {
                        if reply.kind == .done {
                            // Suppress routine action confirmations; acknowledge silently.
                        } else {
                            if let prior = batchReply, reply.kind == .reply {
                                batchReply = prior.appending(reply)
                            } else {
                                flushReply()
                                batchReply = reply
                            }
                            if !ReplyPipeline.nextInkCommandCoalesces(in:commands,after:index,receipts:receipts,allowed:allowed) {
                                flushReply()
                            }
                        }
                    } else if ReplyPipeline.shouldClearNote(note) {
                        display(nil)
                    }
                }
                if !handled { diagnostics.record(.feedback,allowed ? .unsupported : .paused,since:began,arrival:arrival) }
                var result: [String:Any] = ["command_id":cmd.id,"status":handled ? "succeeded" : "failed",
                    "timestamp":Int((ProcessInfo.processInfo.systemUptime-origin)*1e6)]
                if !handled { result["code"] = "execution_failed" }
                receipts[cmd.id] = result
                results.append(result)
            }
            flushReply()
            if !results.isEmpty {
                do {
                    let replyID = UUID().uuidString
                    let reply: [String:Any] = ["type":"computer.command.results","event_id":replyID,"results":results,"held_modifiers":[String]()]
                    let buffer = RTCDataBuffer(data:try JSONSerialization.data(withJSONObject:reply),isBinary:false)
                    let sent = ProcessInfo.processInfo.systemUptime
                    guard channel?.sendData(buffer) == true else {
                        stop("Could not acknowledge command.", .replyFailed)
                        return
                    }
                    diagnostics.sentReply(id:replyID,at:sent)
                } catch {
                    stop("Could not acknowledge command.", .replyFailed)
                }
            }
        }
    }

    private func valid(_ f: RemoteDisplayFrame) -> Bool {
        f.metadata.orientation == .portrait && f.image.width == Int(originalSize.width) &&
        f.image.height == Int(originalSize.height) && (0...1.5).contains(-f.metadata.receivedAt.timeIntervalSinceNow)
    }

    private func receive(_ bytes: Data, _ model: ProbeModel, arrival: Double) async throws {
        failure = .invalidEvent
        guard let event = try JSONSerialization.jsonObject(with:bytes) as? [String:Any] else { return }
        if let progress = SessionNote.label(event) {
            if !checking, arrival >= acceptingNotesSince { display(progress,arrival:arrival) }
            return
        }
        switch event["type"] as? String {
        case "computer.safety.started": cancelContact(); checking = true; return
        case "computer.safety.finished":
            guard event["outcome"] as? String != "blocked" else { failure = .safetyBlocked; throw GlideError("OpenAI blocked the action.") }
            checking = false; return
        case "error":
            diagnostics.serviceError(event,arrival:arrival)
            failure = .serviceError
            throw GlideError("The service returned an error. Check the last action before starting again.")
        case "session.closed":
            failure = .serviceEnded
            throw GlideError("Skydive ended the session.")
        case "computer.commands": diagnostics.batch()
        default: return
        }
        var results = [[String:Any]]()
        let updates = (event["updates"] as? [[String:Any]] ?? []).filter { $0["op"] as? String == "ready" }
        var batchReply: SessionNote?
        func flushReply() {
            guard let reply = batchReply else { return }
            batchReply = nil
            display(reply,arrival:arrival)
            ReplyInbox.shared.receive(SavedReply(id:UUID(),date:Date(),note:reply))
        }
        defer { flushReply() }
        for (index,item) in updates.enumerated() {
            try Task.checkCancellation()
            guard let id = item["command_id"] as? String, !id.isEmpty,
                  let body = item["command"] as? [String:Any] else { throw GlideError("Invalid command.") }
            if let result = receipts[id] { results.append(result); continue }
            let kind = body["type"] as? String
            if kind != "computer.ink" { flushReply() }
            let began = ProcessInfo.processInfo.systemUptime
            let launch = QuickLaunch.parse(body)
            let actionKind: GlideReport.Kind
            if let launch { actionKind = launch == .routine ? .shortcut : .launch }
            else { actionKind = GlideCursor.requestsHome(body) ? .home : .init(command:kind) }
            // Text replies never enter the touch or keyboard decoder.
            if kind == "computer.ink" || kind == "computer.annotations.clear" {
                let reply = SessionNote.ink(body)
                let allowed = streaming && arrival >= acceptingNotesSince
                let handled = allowed && (reply != nil || kind == "computer.annotations.clear")
                if handled {
                    if let reply {
                        if reply.kind == .done {
                            // Suppress routine action confirmations; acknowledge silently.
                        } else {
                            if let prior = batchReply, reply.kind == .reply {
                                batchReply = prior.appending(reply)
                            } else {
                                flushReply()
                                batchReply = reply
                            }
                            if !ReplyPipeline.nextInkCoalesces(in:updates,after:index,receipts:receipts,allowed:allowed) {
                                flushReply()
                            }
                        }
                    } else if ReplyPipeline.shouldClearNote(note) { display(nil) }
                }
                if !handled { diagnostics.record(.feedback,allowed ? .unsupported : .paused,since:began,arrival:arrival) }
                var result: [String:Any] = ["command_id":id,"status":handled ? "succeeded" : "failed",
                    "timestamp":Int((ProcessInfo.processInfo.systemUptime-origin)*1e6)]
                if !handled { result["code"] = "execution_failed" }
                receipts[id] = result
                results.append(result)
                continue
            }
            if kind == "computer.confirm" {
                diagnostics.record(actionKind,.ended,since:began)
                failure = .confirmation
                throw GlideError("Stopped for a request requiring confirmation.") }
            if kind == "computer.hangup" {
                diagnostics.record(actionKind,.ended,since:began)
                stop("Voice assistant ended the call.", .hangup); return
            }
            var linkPath: GlideReport.LinkPath?
            var pickupMs: Int?
            var serviceMs: Int?
            var unconfirmed = false
            var scrollStep: GlideReport.Scroll?
            var tapPoint: CGPoint?
            var tapped = false
            var navigated = false
            var verticalScroll = false
            var issue: GlideReport.Result = .paused
            let before = inputs
            var receipt: [String:Any] = ["command_id":id,"status":"succeeded"]
            do {
                let current = transition
                guard streaming, leftApp == model.backgrounded,
                      launch != nil || GlideCursor.permitsCommand(body, outsideApp:leftApp) else { throw GlideError("Screen control paused.") }
                guard feedback.accepts(arrival:arrival,kind:kind) else {
                    issue = .oldView
                    throw GlideError("Waiting for a command based on the new screen.")
                }
                // The server can batch a tap and subsequent typing. Give the next
                // frame time to arrive instead of rejecting all but the first input.
                let until = ContinuousClock.now.advanced(by:.milliseconds(1200))
                try await frameGate.wait(until:until) {
                    frameTime <= max(lastAction,shareAfter) && transition == current
                }
                diagnostics.frameWait(since:began)
                issue = transition != current ? .screenChanged : (!model.inputReady ? .inputUnavailable : .frameTimeout)
                guard transition == current, streaming, leftApp == model.backgrounded,
                      frameTime > max(lastAction,shareAfter) else { throw GlideError("Screen changed.") }
                issue = actionKind == .unknown ? .unsupported : .invalidAction
                let verticalDrag = cursor.isVerticalDrag
                if kind == "computer.wait" || kind == "computer.sleep" {
                    let seconds = (body["duration"] ?? body["seconds"]) as? Double ?? ((body["ms"] as? Double ?? 250) / 1000)
                    try await Task.sleep(for:.seconds(min(2,max(0,seconds))))
                } else if kind == "computer.inspect" {
                    // Frames are sent continuously by the capture task.
                } else if let events = try cursor.contact(body) {
                    issue = checking ? .safetyCheck : .inputUnavailable
                    guard !checking, leftApp, model.backgrounded, let device, model.inputReady,
                          model.session?.id == device.id, model.latestFrame.map(valid) == true else {
                        throw GlideError("Touch unavailable.")
                    }
                    issue = .deliveryFailed
                    if !touching {
                        contactStart = began
                        lastMovement = 0
                    }
                    // Let vertical lists stop under the finger. Keep paging
                    // gestures quick and retain the longer icon drop hold.
                    let longPress = began-contactStart >= 0.5
                    if kind == "computer.release", lastMovement > 0, longPress || verticalDrag {
                        let remaining = (longPress ? 0.16 : 0.12) - (began-lastMovement)
                        if remaining > 0 { try await Task.sleep(for:.seconds(remaining)) }
                        guard transition == current, touching else { throw GlideError("Drag cancelled.") }
                    }
                    touching = true
                    resetTouchTimeout()
                    let motionStart = ContinuousClock.now
                    for (i,event) in events.enumerated() {
                        // Schedule against the start of this segment so transport
                        // delays do not compound with an extra delay at every point.
                        if i > 0 {
                            try await Task.sleep(until:motionStart.advanced(by:.milliseconds(i*22)),clock:.continuous)
                        }
                        try Task.checkCancellation()
                        guard transition == current, streaming, leftApp, model.backgrounded, model.inputReady,
                              model.session?.id == device.id else { throw GlideError("Touch interrupted.") }
                        try await device.command(CellUseRuntime.nativeCommand(event,width:Int(originalSize.width),height:Int(originalSize.height)))
                    }
                    try Task.checkCancellation()
                    guard transition == current else { throw GlideError("Touch interrupted.") }
                    inputs += 1
                    if kind == "computer.move" { lastMovement = ProcessInfo.processInfo.systemUptime }
                    if kind == "computer.release" {
                        navigated = true
                        verticalScroll = verticalDrag
                        touching = false
                        contactTimeout?.cancel()
                        lastAction = Date()
                    }
                } else if let launch {
                    issue = checking ? .safetyCheck : .inputUnavailable
                    guard !checking, !touching, cursor.dragStart == nil, model.inputReady,
                          let device, model.session?.id == device.id, model.latestFrame.map(valid) == true,
                          Date().timeIntervalSince(frameTime) < 1.5,
                          launch.permitted(disabled:UserDefaults.standard.bool(forKey:"launch.disabled"),
                              routineEnabled:UserDefaults.standard.bool(forKey:"launch.alarmRoutine"),
                              outside:leftApp,attempted:failedLaunches) else { throw GlideError("Launch unavailable.") }
                    // An open callback acknowledges the handoff only. Require a fresh
                    // view before accepting another command, even across scene changes.
                    let sessionID = generation
                    let (opened,path) = try await launcher.openApp(launch) {
                        streaming && !checking && generation == sessionID && model.session?.id == device.id
                    }
                    linkPath = path
                    pickupMs = launcher.pickupMs
                    serviceMs = launcher.serviceMs
                    try Task.checkCancellation()
                    guard sessionID == generation, streaming else { throw GlideError("Session changed.") }
                    if path.blocksRepeat || launch == .routine { failedLaunches.insert(launch) }
                    issue = .deliveryFailed
                    guard opened || path.needsVerification else { throw GlideError("Use visual navigation.") }
                    // A timed-out request may still have foregrounded the app.
                    // Keep the navigation fence until a post-launch image is sent.
                    if opened { inputs += 1 }
                    else {
                        unconfirmed = true
                        failedInputs += 1
                        receipt["status"] = "failed"
                        receipt["code"] = "execution_failed"
                    }
                    navigated = true
                    lastAction = Date()
                    shareAfter = lastAction.addingTimeInterval(0.35)
                    frameTime = .distantPast
                } else if GlideCursor.requestsHome(body) {
                    issue = checking ? .safetyCheck : .inputUnavailable
                    guard !checking, let device, model.session?.id == device.id, model.inputReady,
                          frameTime > lastAction,
                          Date().timeIntervalSince(frameTime) < 1.5, model.latestFrame.map(valid) == true
                    else { throw GlideError("Home unavailable.") }
                    issue = .deliveryFailed
                    try await device.command(.buttonTap(.home))
                    try Task.checkCancellation()
                    inputs += 1
                    lastAction = Date()
                    navigated = true
                    shareAfter = lastAction.addingTimeInterval(0.35)
                    frameTime = .distantPast
                    cursor = GlideCursor(width:cursor.width,height:cursor.height)
                } else if let action = try cursor.decode(body) {
                    issue = checking ? .safetyCheck : .inputUnavailable
                    guard !checking, let device, frameTime > lastAction else { throw GlideError("Input unavailable.") }
                    if case let .tap(x,y) = action { tapped = true; tapPoint = CGPoint(x:x,y:y) }
                    let size = originalSize
                    issue = .deliveryFailed
                    if case let .swipe(x,y,endX,endY,_) = action {
                        navigated = true
                        if kind == "computer.scroll" {
                            let distance = abs(endY-y)
                            if abs(endX-x) > distance { scrollStep = .horizontal }
                            else if distance < 0.15 { scrollStep = endY < y ? .fineDown : .fineUp }
                            else if distance < 0.4 { scrollStep = endY < y ? .normalDown : .normalUp }
                            else { scrollStep = endY < y ? .largeDown : .largeUp }
                        }
                        verticalScroll = kind != "computer.hotkey" && abs(endY-y) > abs(endX-x)
                    }
                    // Never send the model a partial scroll as the next actionable view.
                    scrollInFlight = kind == "computer.scroll"
                    defer { scrollInFlight = false }
                    let pace = navigated ? 1.0 : 0.65
                    try await PhoneInputDelivery.deliver(action,settleVertical:kind != "computer.hotkey",contextIsValid:{
                        self.transition == current && self.streaming && self.leftApp && model.backgrounded && model.inputReady &&
                        model.session?.id == device.id && Date().timeIntervalSince(self.frameTime) < 1.5 &&
                        model.latestFrame.map(self.valid) == true
                    },send:{ event in
                        try await device.command(CellUseRuntime.nativeCommand(event,width:Int(size.width),height:Int(size.height)))
                    },sleep:{ delay in try await Task.sleep(for:.seconds(delay * pace)) })
                    try Task.checkCancellation()
                    inputs += 1; lastAction = Date()
                }
                try Task.checkCancellation()
                let outcome: GlideReport.Result = unconfirmed ? .deliveryFailed : (inputs > before ? .accepted : .processed)
                diagnostics.record(actionKind,outcome,since:began,arrival:arrival,scroll:scrollStep,
                                   link:linkPath,pickupMs:pickupMs,serviceMs:serviceMs)
                if inputs > before && streaming {
                    activity.performedAction()
                    lastHelp = nil
                    if note?.kind == .help || note?.kind == .done { display(nil) }
                }
                if (navigated || tapped) && streaming {
                    if note == nil {
                        display(SessionNote(.progress,verticalScroll ? "Scrolling…" : "Checking the screen…"))
                    }
                    feedback.began(at:lastAction,vertical:verticalScroll,tap:tapped,target:tapPoint)
                    if navigated { cursor = GlideCursor(width:cursor.width,height:cursor.height) }
                    // Wait for a post-input image before acknowledging a tap or lift. If
                    // capture stalls, retain the guard against stale input.
                    let timeout = ContinuousClock.now.advanced(by:.milliseconds(2600))
                    try await frameGate.wait(until:timeout) {
                        feedback.pending != nil && streaming
                    }
                    if feedback.pending != nil && streaming {
                        diagnostics.navigationTimeout()
                        display(SessionNote(.help,"Waiting for the screen to settle."))
                    }
                }
            } catch {
                try Task.checkCancellation()
                cancelContact()
                if let delivery = error as? PhoneInputDelivery.Failure {
                    switch delivery {
                    case .contextChanged: issue = .contextChanged
                    case .invalidAction: issue = .invalidAction
                    }
                }
                diagnostics.record(actionKind,issue,since:began,arrival:arrival,scroll:scrollStep,link:linkPath,pickupMs:pickupMs,serviceMs:serviceMs)
                if launch == nil && streaming && arrival >= acceptingNotesSince && !checking {
                    switch issue {
                    case .unsupported, .invalidAction: display(SessionNote(.help,"I can’t perform that action on this iPhone."))
                    case .deliveryFailed, .inputUnavailable: display(SessionNote(.help,"I couldn’t control this screen. Try again."))
                    case .frameTimeout: display(SessionNote(.help,"I couldn’t see an updated screen."))
                    default: break
                    }
                }
                // Keep stale commands blocked. Use the previously accepted
                // failure receipt without replaying input on a changed screen.
                if issue != .oldView { failedInputs += 1 }
                receipt["status"] = "failed"
                receipt["code"] = "execution_failed"
            }
            receipt["timestamp"] = Int((ProcessInfo.processInfo.systemUptime-origin)*1e6)
            receipts[id] = receipt; results.append(receipt)
        }
        if !results.isEmpty {
            failure = .replyFailed
            let replyID = UUID().uuidString
            let reply: [String:Any] = ["type":"computer.command.results","event_id":replyID,"results":results,"held_modifiers":[String]()]
            let buffer = RTCDataBuffer(data:try JSONSerialization.data(withJSONObject:reply),isBinary:false)
            let sent = ProcessInfo.processInfo.systemUptime
            guard channel?.sendData(buffer) == true else { throw GlideError("Could not acknowledge command.") }
            diagnostics.sentReply(id:replyID,at:sent)

        }
    }
}
