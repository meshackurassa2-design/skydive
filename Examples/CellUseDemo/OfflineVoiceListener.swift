import AVFoundation
import Foundation
import Speech

private final class AudioTapBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private weak var meterAudio: SkydiveAudio?
    private var captureAudio = false
    /// Bounded 16kHz mono PCM16 buffer for optional Gemini/Groq Whisper transcription (max ~10s = 320 KB).
    private var clipSamples: [Int16] = []
    private let maxSamples = 160_000

    init(meterAudio: SkydiveAudio?) {
        self.meterAudio = meterAudio
    }

    func setRequest(_ next: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        request = next
        lock.unlock()
    }

    func setCaptureAudio(_ enabled: Bool) {
        lock.lock()
        captureAudio = enabled
        if !enabled { clipSamples.removeAll(keepingCapacity: false) }
        lock.unlock()
    }

    func resetClip() {
        lock.lock()
        clipSamples.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func consumeWAV() -> Data? {
        lock.lock()
        let samples = clipSamples
        clipSamples.removeAll(keepingCapacity: true)
        lock.unlock()
        // Require at least ~0.25s of audio to avoid sending blank clips.
        guard samples.count >= 4000 else { return nil }
        return Self.makeWAV(samples: samples, sampleRate: 16_000)
    }

    func handleBuffer(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let activeRequest = request
        let meter = meterAudio
        let shouldCapture = captureAudio
        lock.unlock()

        activeRequest?.append(buffer)

        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return }

        var pcm16: [Int16]?
        if let floatData = buffer.floatChannelData?[0] {
            var converted = [Int16](repeating: 0, count: frameCount)
            for i in 0..<frameCount {
                let clamped = max(-1.0, min(1.0, floatData[i]))
                converted[i] = Int16(clamped * 32767.0)
            }
            if let meter {
                converted.withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress {
                        meter.ingestExternalPCM(base, count: frameCount)
                    }
                }
            }
            pcm16 = shouldCapture ? converted : nil
        } else if let int16Data = buffer.int16ChannelData?[0] {
            meter?.ingestExternalPCM(int16Data, count: frameCount)
            if shouldCapture {
                pcm16 = Array(UnsafeBufferPointer(start: int16Data, count: frameCount))
            }
        }

        if let pcm16, shouldCapture {
            let sr = max(16_000.0, buffer.format.sampleRate)
            let stride = max(1, Int((sr / 16_000.0).rounded()))
            lock.lock()
            if clipSamples.count < maxSamples {
                var idx = 0
                while idx < pcm16.count && clipSamples.count < maxSamples {
                    clipSamples.append(pcm16[idx])
                    idx += stride
                }
            }
            lock.unlock()
        }
    }

    private static func makeWAV(samples: [Int16], sampleRate: UInt32) -> Data {
        let dataBytes = UInt32(samples.count * 2)
        var data = Data(capacity: 44 + Int(dataBytes))
        func appendLE32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendLE16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(Data("RIFF".utf8))
        appendLE32(36 + dataBytes)
        data.append(Data("WAVE".utf8))
        data.append(Data("fmt ".utf8))
        appendLE32(16)
        appendLE16(1) // PCM
        appendLE16(1) // mono
        appendLE32(sampleRate)
        appendLE32(sampleRate * 2)
        appendLE16(2)
        appendLE16(16)
        data.append(Data("data".utf8))
        appendLE32(dataBytes)
        samples.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                data.append(UnsafeBufferPointer(start: UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self), count: Int(dataBytes)))
            }
        }
        return data
    }
}

// System callbacks below fire on background queues / the realtime audio thread.
// They must be created outside any @MainActor context, otherwise Swift 6 inserts
// a main-queue isolation check that aborts the app (EXC_BREAKPOINT).
private func requestSpeechAuthorizationNonisolated() async -> SFSpeechRecognizerAuthorizationStatus {
    await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
        SFSpeechRecognizer.requestAuthorization { status in
            cont.resume(returning: status)
        }
    }
}

private func installMeterTapNonisolated(on node: AVAudioInputNode, format: AVAudioFormat, bridge: AudioTapBridge) {
    node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
        bridge.handleBuffer(buffer)
    }
}

private func startRecognitionNonisolated(
    _ recognizer: SFSpeechRecognizer,
    request: SFSpeechAudioBufferRecognitionRequest,
    handler: @escaping @Sendable (String?, Bool, Bool) -> Void
) -> SFSpeechRecognitionTask {
    recognizer.recognitionTask(with: request) { result, error in
        handler(result?.bestTranscription.formattedString, result?.isFinal ?? false, error != nil)
    }
}

/// Continuous background voice listener powered by iOS on-device `SFSpeechRecognizer`
/// with vocabulary biasing (`contextualStrings`) and optional PCM WAV capture for
/// higher-accuracy Gemini / Groq Whisper transcription.
@MainActor final class OfflineVoiceListener {
    private let engine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var bridge: AudioTapBridge?
    private var silenceTimer: Task<Void, Never>?
    private var restartTimer: Task<Void, Never>?
    private var latestTranscript = ""
    private var consumedPrefixCount = 0
    private var running = false
    private var muted = false
    private var preferOfflineOnly = true
    private var captureClips = false
    /// Bumped every recognition cycle so late callbacks from a cancelled task are ignored.
    private var cycleID = 0
    private var currentRequest: SFSpeechAudioBufferRecognitionRequest?
    private var healthTimer: Task<Void, Never>?
    private var inputFormat: AVAudioFormat?
    /// Delivers (Apple Speech transcript, optional 16kHz mono WAV clip for AI refinement).
    var onUtterance: ((String, Data?) -> Void)?
    var onError: ((String) -> Void)?

    static func requestPermission() async -> Bool {
        let micGranted = await AVAudioApplication.requestRecordPermission()
        guard micGranted else { return false }
        let speechStatus = await requestSpeechAuthorizationNonisolated()
        return speechStatus == .authorized
    }

    func start(meterAudio: SkydiveAudio, offlineOnly: Bool, locale: Locale = .current, captureClips: Bool = false) throws {
        stop()
        preferOfflineOnly = offlineOnly
        self.captureClips = captureClips
        meterAudio.resetExternalState()

        let chosen = SFSpeechRecognizer(locale: locale)
            ?? SFSpeechRecognizer(locale: Locale.current)
            ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        guard let chosen else {
            throw GlideError("Speech recognition is unavailable for this language.")
        }
        recognizer = chosen

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw GlideError("Microphone audio format unavailable.")
        }

        let tapBridge = AudioTapBridge(meterAudio: meterAudio)
        tapBridge.setCaptureAudio(captureClips)
        bridge = tapBridge
        inputFormat = format
        inputNode.removeTap(onBus: 0)
        installMeterTapNonisolated(on: inputNode, format: format, bridge: tapBridge)

        engine.prepare()
        try engine.start()
        running = true
        beginRecognitionCycle()
        startHealthCheck()
    }

    /// iOS can silently stop the audio engine (app switch, route change, Siri, calls).
    /// Restart it so the listener never gets stuck on "Listening".
    private func startHealthCheck() {
        healthTimer?.cancel()
        healthTimer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
                guard let self, self.running else { return }
                if !self.engine.isRunning {
                    self.restartEngine()
                }
            }
        }
    }

    private func restartEngine() {
        guard running, let tapBridge = bridge else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }
        tapBridge.setCaptureAudio(captureClips)
        inputNode.removeTap(onBus: 0)
        installMeterTapNonisolated(on: inputNode, format: format, bridge: tapBridge)
        inputFormat = format
        engine.prepare()
        do {
            try engine.start()
            beginRecognitionCycle()
        } catch {
            onError?("Microphone restart failed: \(error.localizedDescription)")
        }
    }

    /// Pauses recognition (e.g. while Skydive is speaking) without stopping the mic engine.
    func setMuted(_ value: Bool) {
        guard value != muted else { return }
        muted = value
        if value {
            cycleID += 1
            silenceTimer?.cancel()
            restartTimer?.cancel()
            bridge?.setRequest(nil)
            bridge?.resetClip()
            currentRequest?.endAudio()
            currentRequest = nil
            recognitionTask?.cancel()
            recognitionTask = nil
            latestTranscript = ""
            consumedPrefixCount = 0
        } else {
            beginRecognitionCycle()
        }
    }

    func stop() {
        running = false
        muted = false
        cycleID += 1
        silenceTimer?.cancel()
        silenceTimer = nil
        restartTimer?.cancel()
        restartTimer = nil
        healthTimer?.cancel()
        healthTimer = nil
        bridge?.setRequest(nil)
        bridge?.setCaptureAudio(false)
        currentRequest?.endAudio()
        currentRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        if engine.isRunning {
            engine.stop()
        }
        engine.inputNode.removeTap(onBus: 0)
        bridge = nil
        latestTranscript = ""
        consumedPrefixCount = 0
    }

    private func beginRecognitionCycle() {
        guard running, !muted, let recognizer else { return }
        cycleID += 1
        let myCycle = cycleID
        silenceTimer?.cancel()
        restartTimer?.cancel()
        // Detach the old request first so its cancellation callback can't restart us again.
        bridge?.setRequest(nil)
        bridge?.resetClip()
        currentRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionTask = nil
        latestTranscript = ""
        consumedPrefixCount = 0

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.contextualStrings = VoiceCorrections.shared.contextualHints()
        if recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        } else if preferOfflineOnly {
            req.requiresOnDeviceRecognition = false
        }

        currentRequest = req
        bridge?.setRequest(req)

        // Apple Speech sessions cap around ~60s; rotate cleanly when idle so continuous sessions last indefinitely.
        restartTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(52)) } catch { return }
            guard let self, self.running, self.cycleID == myCycle else { return }
            if self.latestTranscript.count <= self.consumedPrefixCount {
                self.beginRecognitionCycle()
            }
        }

        recognitionTask = startRecognitionNonisolated(recognizer, request: req) { [weak self] text, isFinal, hasError in
            Task { @MainActor [weak self] in
                // Ignore callbacks from older (cancelled) recognition tasks.
                guard let self, self.running, self.cycleID == myCycle else { return }
                if let text {
                    self.handlePartial(text, isFinal: isFinal)
                }
                if isFinal || hasError {
                    self.flushCurrentSegment()
                    do { try await Task.sleep(for: .milliseconds(hasError ? 400 : 120)) } catch { return }
                    if self.running, self.cycleID == myCycle { self.beginRecognitionCycle() }
                }
            }
        }
    }

    private func handlePartial(_ fullText: String, isFinal: Bool) {
        guard fullText != latestTranscript else { return }
        latestTranscript = fullText
        silenceTimer?.cancel()
        if isFinal {
            flushCurrentSegment()
            return
        }
        let myCycle = cycleID
        silenceTimer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(680)) } catch { return }
            guard let self, self.running, self.cycleID == myCycle else { return }
            self.flushCurrentSegment()
            // Start a clean recognizer for the next command so old text never piles up.
            self.beginRecognitionCycle()
        }
    }

    private func flushCurrentSegment() {
        silenceTimer?.cancel()
        let full = latestTranscript
        guard full.count > consumedPrefixCount else { return }
        let idx = full.index(full.startIndex, offsetBy: consumedPrefixCount)
        let segment = String(full[idx...]).trimmingCharacters(in: .whitespacesAndNewlines)
        consumedPrefixCount = full.count
        guard segment.count >= 2 else { return }
        let wav = captureClips ? bridge?.consumeWAV() : nil
        onUtterance?(segment, wav)
    }
}
