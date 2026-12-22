import Foundation
import Observation
import llama

enum LocalLlamaError: LocalizedError {
    case modelNotDownloaded
    case loadFailed
    case decodeFailed

    var errorDescription: String? {
        switch self {
        case .modelNotDownloaded: "Download the Offline AI Brain in Settings first."
        case .loadFailed: "Could not load the offline AI model into memory."
        case .decodeFailed: "Offline AI inference was interrupted."
        }
    }
}

/// Thread-safe, background-safe CPU/Accelerate wrapper around `llama.xcframework`.
/// Uses `n_gpu_layers = 0` so iOS never blocks or terminates inference when Skydive
/// runs in the background while another app is open in the foreground.
private final class LlamaBox: @unchecked Sendable {
    private let lock = NSLock()
    private var model: OpaquePointer?
    private var context: OpaquePointer?
    private var vocab: OpaquePointer?
    private var batch: OpaquePointer?
    private var sampler: UnsafeMutablePointer<llama_sampler>?
    private let loadedPath: String

    init(path: String) throws {
        self.loadedPath = path
        llama_backend_init()
        var mparams = llama_model_default_params()
        mparams.n_gpu_layers = 0
        let loadedModel: OpaquePointer? = llama_model_load_from_file(path, mparams)
        guard let loadedModel else {
            throw LocalLlamaError.loadFailed
        }

        let threads = Int32(max(2, min(4, ProcessInfo.processInfo.processorCount - 2)))
        var cparams = llama_context_default_params()
        cparams.n_ctx = 1536
        cparams.n_batch = 512
        cparams.n_threads = threads
        cparams.n_threads_batch = threads

        let loadedCtx: OpaquePointer? = llama_init_from_model(loadedModel, cparams)
        guard let loadedCtx else {
            llama_model_free(loadedModel)
            throw LocalLlamaError.loadFailed
        }

        let loadedVocab: OpaquePointer? = llama_model_get_vocab(loadedModel)
        let loadedBatch: OpaquePointer? = llama_batch_ext_init(loadedCtx)
        let sparams = llama_sampler_chain_default_params()
        let loadedSampler: UnsafeMutablePointer<llama_sampler>? = llama_sampler_chain_init(sparams)
        guard let loadedVocab, let loadedBatch, let loadedSampler else {
            if let loadedSampler { llama_sampler_free(loadedSampler) }
            if let loadedBatch { llama_batch_ext_free(loadedBatch) }
            llama_free(loadedCtx)
            llama_model_free(loadedModel)
            throw LocalLlamaError.loadFailed
        }
        llama_sampler_chain_add(loadedSampler, llama_sampler_init_temp(0.1))
        llama_sampler_chain_add(loadedSampler, llama_sampler_init_dist(42))

        self.model = loadedModel
        self.context = loadedCtx
        self.vocab = loadedVocab
        self.batch = loadedBatch
        self.sampler = loadedSampler
    }

    var path: String { loadedPath }

    deinit {
        if let sampler { llama_sampler_free(sampler) }
        if let batch { llama_batch_ext_free(batch) }
        if let context { llama_free(context) }
        if let model { llama_model_free(model) }
    }

    func generateJSON(system: String, user: String, maxTokens: Int32 = 96) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        guard let context, let vocab, let batch, let sampler else {
            throw LocalLlamaError.loadFailed
        }

        let prompt = "<|im_start|>system\n\(system)<|im_end|>\n<|im_start|>user\n\(user)<|im_end|>\n<|im_start|>assistant\n{"
        let tokens = Self.tokenize(vocab: vocab, text: prompt, addBos: false)
        guard !tokens.isEmpty, tokens.count < 1400 else {
            throw LocalLlamaError.decodeFailed
        }

        if let mem = llama_get_memory(context) {
            llama_memory_clear(mem, true)
        }
        llama_batch_ext_clear(batch)

        for (index, tok) in tokens.enumerated() {
            let idx = llama_batch_ext_add_token(batch, 0, tok)
            if idx < 0 { throw LocalLlamaError.decodeFailed }
            var pos = Int32(index)
            llama_batch_ext_set_pos(batch, idx, &pos)
            llama_batch_ext_set_output_logits(batch, idx, index == tokens.count - 1)
        }

        guard llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0 else {
            throw LocalLlamaError.decodeFailed
        }

        var output = "{"
        var pendingUTF8: [CChar] = []
        var curPos = Int32(tokens.count)
        var braceDepth = 1
        var inString = false
        var escaped = false

        for _ in 0..<maxTokens {
            if Task.isCancelled { throw CancellationError() }
            let nextToken = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocab, nextToken) { break }

            let piece = Self.tokenToPiece(vocab: vocab, token: nextToken)
            pendingUTF8.append(contentsOf: piece)
            if let str = String(validating: pendingUTF8.map { UInt8(bitPattern: $0) }, as: UTF8.self) {
                pendingUTF8.removeAll()
                for ch in str {
                    output.append(ch)
                    if escaped {
                        escaped = false
                    } else if ch == "\\" && inString {
                        escaped = true
                    } else if ch == "\"" {
                        inString.toggle()
                    } else if !inString {
                        if ch == "{" { braceDepth += 1 }
                        else if ch == "}" {
                            braceDepth -= 1
                            if braceDepth <= 0 { return output }
                        }
                    }
                }
            }

            llama_batch_ext_clear(batch)
            let idx = llama_batch_ext_add_token(batch, 0, nextToken)
            if idx < 0 { break }
            var pos = curPos
            llama_batch_ext_set_pos(batch, idx, &pos)
            llama_batch_ext_set_output_logits(batch, idx, true)
            curPos += 1
            if llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch) != 0 { break }
        }
        if !output.hasSuffix("}") { output.append("}") }
        return output
    }

    private static func tokenize(vocab: OpaquePointer, text: String, addBos: Bool) -> [llama_token] {
        let utf8Count = text.utf8.count
        let cap = utf8Count + 16
        let buf = UnsafeMutablePointer<llama_token>.allocate(capacity: cap)
        defer { buf.deallocate() }
        let count = llama_tokenize(vocab, text, Int32(utf8Count), buf, Int32(cap), addBos, true)
        guard count > 0 else { return [] }
        return (0..<Int(count)).map { buf[$0] }
    }

    private static func tokenToPiece(vocab: OpaquePointer, token: llama_token) -> [CChar] {
        let small = UnsafeMutablePointer<CChar>.allocate(capacity: 16)
        small.initialize(repeating: 0, count: 16)
        defer { small.deallocate() }
        let n = llama_token_to_piece(vocab, token, small, 16, 0, false)
        if n >= 0 {
            return Array(UnsafeBufferPointer(start: small, count: Int(n)))
        }
        let needed = Int(-n)
        let large = UnsafeMutablePointer<CChar>.allocate(capacity: needed)
        large.initialize(repeating: 0, count: needed)
        defer { large.deallocate() }
        let n2 = llama_token_to_piece(vocab, token, large, Int32(needed), 0, false)
        guard n2 > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: large, count: Int(n2)))
    }
}

actor LocalLlamaActor {
    static let shared = LocalLlamaActor()
    private var engine: LlamaBox?

    func unload() {
        engine = nil
    }

    func completeJSON(modelPath: String, system: String, user: String) async throws -> String {
        if engine?.path != modelPath {
            engine = nil
            engine = try LlamaBox(path: modelPath)
        }
        guard let box = engine else { throw LocalLlamaError.loadFailed }
        return try await Task.detached(priority: .userInitiated) {
            try box.generateJSON(system: system, user: user)
        }.value
    }
}

@MainActor @Observable final class OfflineModelStore: NSObject {
    static let shared = OfflineModelStore()
    nonisolated static let modelFilename = "qwen2.5-0.5b-instruct-q4_k_m.gguf"
    nonisolated static let downloadURL = URL(string: "https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/main/qwen2.5-0.5b-instruct-q4_k_m.gguf")!

    private(set) var isDownloaded = false
    private(set) var isDownloading = false
    private(set) var progress: Double = 0
    private(set) var downloadedMB: Double = 0
    private(set) var totalMB: Double = 468.6
    private(set) var errorMessage = ""

    @ObservationIgnored private var downloadTask: URLSessionDownloadTask?
    @ObservationIgnored private var session: URLSession?

    var modelURL: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? URL.documentsDirectory
        var dir = base.appending(path: "SkydiveModels", directoryHint: .isDirectory)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
        }
        return dir.appending(path: Self.modelFilename)
    }

    override init() {
        super.init()
        refreshState()
    }

    func refreshState() {
        let path = modelURL.path
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let size = attrs[.size] as? Int64, size > 100_000_000 {
            isDownloaded = true
            downloadedMB = Double(size) / (1024 * 1024)
        } else {
            isDownloaded = false
        }
    }

    func startDownload() {
        guard !isDownloading else { return }
        errorMessage = ""
        isDownloading = true
        progress = 0
        downloadedMB = 0
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        let s = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        session = s
        let task = s.downloadTask(with: Self.downloadURL)
        downloadTask = task
        task.resume()
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        session?.invalidateAndCancel()
        session = nil
        isDownloading = false
        progress = 0
    }

    func deleteModel() {
        cancelDownload()
        Task { await LocalLlamaActor.shared.unload() }
        try? FileManager.default.removeItem(at: modelURL)
        refreshState()
    }
}

extension OfflineModelStore: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        let writtenMB = Double(totalBytesWritten) / (1024 * 1024)
        let expectedMB = totalBytesExpectedToWrite > 0 ? Double(totalBytesExpectedToWrite) / (1024 * 1024) : 468.6
        let frac = expectedMB > 0 ? min(1, max(0, writtenMB / expectedMB)) : 0
        Task { @MainActor in
            self.downloadedMB = writtenMB
            self.totalMB = expectedMB
            self.progress = frac
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        let fm = FileManager.default
        let base = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)) ?? URL.documentsDirectory
        var dir = base.appending(path: "SkydiveModels", directoryHint: .isDirectory)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        let dest = dir.appending(path: OfflineModelStore.modelFilename)
        try? fm.removeItem(at: dest)
        var moveError: String?
        do {
            try fm.moveItem(at: location, to: dest)
            var fileVals = URLResourceValues()
            fileVals.isExcludedFromBackup = true
            var mutableDest = dest
            try? mutableDest.setResourceValues(fileVals)
        } catch {
            moveError = error.localizedDescription
        }
        Task { @MainActor in
            self.isDownloading = false
            self.downloadTask = nil
            if let moveError {
                self.errorMessage = "Save failed: \(moveError)"
            }
            self.refreshState()
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let error else { return }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return }
        let msg = error.localizedDescription
        Task { @MainActor in
            self.isDownloading = false
            self.downloadTask = nil
            self.errorMessage = "Download failed: \(msg)"
        }
    }
}

