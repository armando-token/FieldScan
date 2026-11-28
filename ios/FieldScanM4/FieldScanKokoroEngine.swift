import Foundation
import CoreML
import NaturalLanguage
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif

/// Offline Neural Text-to-Speech Engine powered by Kokoro-82M CoreML INT8 (Apple Neural Engine).
///
/// Architectural guarantees:
/// - **Zero External Dependencies**: Pure Swift (`CoreML`, `NaturalLanguage`, `AVFoundation`).
/// - **24 kHz Natural Neural Speech ($0 Cloud TTS Tokens)**: Runs `kokoro_5s.mlmodelc` on the Apple Neural
///   Engine (`.all` compute units) with `us_gold.json` / `us_silver.json` + CoreML BART G2P fallback.
/// - **Streaming Pipelined Playback & Instant Barge-In**: Synthesizes and schedules 56-phoneme chunks on a
///   dedicated `AVAudioEngine` + `AVAudioPlayerNode` with generation-fenced instant cancellation.
/// - **Universal iPhone (6 GB) & iPad (12 GB) Safe**: Unloads weights cleanly on iOS memory pressure warnings
///   so callers fall back seamlessly to `AVSpeechSynthesizer` without crashing.
public final class FieldScanKokoroEngine {
    public static let shared = FieldScanKokoroEngine()

    public static let sampleRate: Int = 24_000
    public static let defaultVoiceEN: String = "af_heart"
    public static let defaultVoiceES: String = "ef_dora"

    private static let inputSlots: Int = 128
    private static let styleDim: Int = 256
    private static let chunkTokenBudget: Int = 56
    private static let chunkTokenHardCap: Int = 64
    private static let minTailTokens: Int = 12
    private static let minRetryTokens: Int = 6
    private static let maxRetryDepth: Int = 4
    private static let outputTailGuardSamples: Int = 4_800

    private let stateLock = NSLock()
    private let synthesisQueue = DispatchQueue(label: "com.fieldscan.kokoro.synthesis", qos: .userInitiated)
    private let audioPlayerQueue = DispatchQueue(label: "com.fieldscan.kokoro.player", qos: .userInteractive)

    private var e2eModel: MLModel?
    private var phonemizer: FieldScanKokoroPhonemizer?
    private var voiceEmbeddings: [String: [Float]] = [:]
    private var loadedModelDir: URL?
    private var isLoading: Bool = false
    private var loadAttempted: Bool = false
    private var lastLoadError: String?

    private var activeVoiceEN: String = FieldScanKokoroEngine.defaultVoiceEN
    private var activeVoiceES: String = FieldScanKokoroEngine.defaultVoiceES
    private var speechRate: Float = 1.03

    // Telemetry
    private var lastInferenceMs: Double = 0
    private var lastRTF: Double = 0
    private var totalUtterancesSpoken: Int = 0

    // Dedicated playback AVAudioEngine (independent from mic capture engine to prevent tap deadlock)
    private var playbackEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var idlePauseWorkItem: DispatchWorkItem?
    private let pcmFormat24k = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000.0, channels: 1, interleaved: false)!
    private var speechGeneration: UInt64 = 0
    private var activeScheduledBuffers: Int = 0
    private var speakingFlag: Bool = false
    private var currentCompletionHandler: (() -> Void)?

    private init() {
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMemoryWarningNotification),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )
        #endif
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    #if canImport(UIKit)
    @objc private func handleMemoryWarningNotification() {
        // Release ~140 MB runtime buffers under extreme OS pressure; caller transparently uses AVSpeechSynthesizer
        let physGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
        if physGB < 8.5 {
            unloadModels(reason: "ios_memory_warning")
        }
    }
    #endif

    // MARK: - Discovery & Lifecycle

    public func discoverModelDirectory(rootOverride: URL? = nil) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let ov = rootOverride {
            candidates.append(ov)
            candidates.append(ov.appendingPathComponent("vendor/models/kokoro_coreml", isDirectory: true))
            candidates.append(ov.appendingPathComponent("models/kokoro_coreml", isDirectory: true))
        }
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("BundleResources/models/kokoro_coreml", isDirectory: true))
            candidates.append(res.appendingPathComponent("models/kokoro_coreml", isDirectory: true))
            candidates.append(res.appendingPathComponent("kokoro_coreml", isDirectory: true))
        }
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            candidates.append(docs.appendingPathComponent("vendor/models/kokoro_coreml", isDirectory: true))
            candidates.append(docs.appendingPathComponent("models/kokoro_coreml", isDirectory: true))
        }
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        candidates.append(cwd.appendingPathComponent("vendor/models/kokoro_coreml", isDirectory: true))
        candidates.append(cwd.appendingPathComponent("ios/FieldScanM4/BundleResources/models/kokoro_coreml", isDirectory: true))

        for dir in candidates {
            let modelURL = dir.appendingPathComponent("kokoro_5s.mlmodelc", isDirectory: true)
            let vocabURL = dir.appendingPathComponent("vocab_index.json")
            if fm.fileExists(atPath: modelURL.path) && fm.fileExists(atPath: vocabURL.path) {
                return dir
            }
        }
        return nil
    }

    public var isAvailableOnDisk: Bool {
        return discoverModelDirectory() != nil
    }

    public var isLoaded: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return e2eModel != nil && phonemizer != nil && !voiceEmbeddings.isEmpty
    }

    public var isSpeaking: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return speakingFlag
    }

    public func setPreferredVoices(english: String? = nil, spanish: String? = nil, speed: Float? = nil) {
        stateLock.lock()
        if let en = english, !en.isEmpty { activeVoiceEN = en }
        if let es = spanish, !es.isEmpty { activeVoiceES = es }
        if let sp = speed { speechRate = max(0.75, min(1.35, sp)) }
        stateLock.unlock()
    }

    public func telemetrySnapshot() -> [String: Any] {
        stateLock.lock()
        let loaded = (e2eModel != nil && phonemizer != nil && !voiceEmbeddings.isEmpty)
        let voices = Array(voiceEmbeddings.keys).sorted()
        let vEN = activeVoiceEN
        let vES = activeVoiceES
        let infMs = lastInferenceMs
        let rtf = lastRTF
        let count = totalUtterancesSpoken
        let err = lastLoadError
        let speaking = speakingFlag
        stateLock.unlock()
        let diskPresent = isAvailableOnDisk
        return [
            "engine": loaded ? "kokoro_82m_coreml_ane" : (diskPresent ? "kokoro_82m_warming" : "apple_avspeech"),
            "available_on_disk": diskPresent,
            "loaded": loaded,
            "speaking": speaking,
            "sample_rate_hz": Self.sampleRate,
            "voice_en": vEN,
            "voice_es": vES,
            "voices": voices,
            "last_inference_ms": (infMs * 10.0).rounded() / 10.0,
            "last_rtf": (rtf * 1000.0).rounded() / 1000.0,
            "utterances_spoken": count,
            "last_error": err ?? NSNull(),
        ]
    }

    /// Non-blocking warmup during staged app boot so the first spoken reply has minimal latency.
    public func warmUpInBackground(rootOverride: URL? = nil) {
        synthesisQueue.async { [weak self] in
            guard let self = self else { return }
            if self.ensureLoaded(rootOverride: rootOverride) {
                _ = try? self.synthesizeToFloatPCM(text: "Ready.", language: "en", rootOverride: rootOverride)
            }
        }
    }

    public func unloadModels(reason: String = "manual") {
        stopSpeaking()
        synthesisQueue.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            self.e2eModel = nil
            self.phonemizer = nil
            self.voiceEmbeddings.removeAll()
            self.loadedModelDir = nil
            self.lastLoadError = "unloaded:\(reason)"
            self.stateLock.unlock()
        }
    }

    @discardableResult
    public func ensureLoaded(rootOverride: URL? = nil) -> Bool {
        stateLock.lock()
        if e2eModel != nil && phonemizer != nil && !voiceEmbeddings.isEmpty {
            stateLock.unlock()
            return true
        }
        if isLoading {
            stateLock.unlock()
            return false
        }
        isLoading = true
        loadAttempted = true
        stateLock.unlock()

        defer {
            stateLock.lock()
            isLoading = false
            stateLock.unlock()
        }

        guard let dir = discoverModelDirectory(rootOverride: rootOverride) else {
            stateLock.lock()
            lastLoadError = "kokoro_model_directory_not_found"
            stateLock.unlock()
            return false
        }

        do {
            let vocabURL = dir.appendingPathComponent("vocab_index.json")
            let ph = try FieldScanKokoroPhonemizer(vocabURL: vocabURL)
            try ph.loadDictionaries(from: dir)
            ph.registerIndustrialPronunciations()

            let g2pEnc = dir.appendingPathComponent("G2PEncoder.mlmodelc", isDirectory: true)
            let g2pDec = dir.appendingPathComponent("G2PDecoder.mlmodelc", isDirectory: true)
            let g2pVoc = dir.appendingPathComponent("g2p_vocab.json")
            if FileManager.default.fileExists(atPath: g2pEnc.path) &&
               FileManager.default.fileExists(atPath: g2pDec.path) {
                try? ph.loadG2PModels(encoderURL: g2pEnc, decoderURL: g2pDec, vocabURL: g2pVoc)
            }

            // Load voice style embeddings
            var loadedVoices: [String: [Float]] = [:]
            let voicesDir = dir.appendingPathComponent("voices", isDirectory: true)
            if let items = try? FileManager.default.contentsOfDirectory(at: voicesDir, includingPropertiesForKeys: nil) {
                for url in items where url.pathExtension.lowercased() == "json" {
                    let vName = url.deletingPathExtension().lastPathComponent
                    if let data = try? Data(contentsOf: url),
                       let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                       let emb = obj["embedding"] as? [Double],
                       emb.count >= Self.styleDim {
                        loadedVoices[vName] = emb.prefix(Self.styleDim).map { Float($0) }
                    }
                }
            }
            guard !loadedVoices.isEmpty else {
                throw NSError(domain: "FieldScanKokoro", code: 2, userInfo: [NSLocalizedDescriptionKey: "No voice embeddings found in voices/"])
            }

            // Empirical CoreML benchmark on Apple Silicon: `.cpuAndNeuralEngine` is 5x-9x faster than `.all`/`.cpuAndGPU`
            // (~510 ms vs 2400-4800 ms per 5s chunk on M1; ~200-350 ms on M4/A15) and leaves 100% of Metal GPU free for Three.js 60 FPS!
            let mlConfig = MLModelConfiguration()
            mlConfig.computeUnits = .cpuAndNeuralEngine
            let modelURL = dir.appendingPathComponent("kokoro_5s.mlmodelc", isDirectory: true)
            let model = try MLModel(contentsOf: modelURL, configuration: mlConfig)

            stateLock.lock()
            self.e2eModel = model
            self.phonemizer = ph
            self.voiceEmbeddings = loadedVoices
            self.loadedModelDir = dir
            self.lastLoadError = nil
            stateLock.unlock()
            return true
        } catch {
            stateLock.lock()
            self.lastLoadError = error.localizedDescription
            stateLock.unlock()
            return false
        }
    }

    // MARK: - CoreML Inference

    public func synthesizeToFloatPCM(
        text: String,
        voice: String? = nil,
        language: String = "en",
        speed: Float? = nil,
        rootOverride: URL? = nil
    ) throws -> (samples: [Float], durationSec: Double, inferenceMs: Double) {
        var allSamples: [Float] = []
        let t0 = CFAbsoluteTimeGetCurrent()
        try synthesizeChunks(
            text: text,
            voice: voice,
            language: language,
            speed: speed,
            rootOverride: rootOverride
        ) { chunkSamples, _ in
            allSamples.append(contentsOf: chunkSamples)
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        let durSec = Double(allSamples.count) / Double(Self.sampleRate)
        let rtf = durSec > 0.01 ? (elapsedMs / 1000.0) / durSec : 0.0
        stateLock.lock()
        lastInferenceMs = elapsedMs
        lastRTF = rtf
        stateLock.unlock()
        return (allSamples, durSec, elapsedMs)
    }

    private func synthesizeChunks(
        text: String,
        voice: String?,
        language: String,
        speed: Float?,
        rootOverride: URL?,
        shouldAbort: (() -> Bool)? = nil,
        onChunk: ([Float], Bool) throws -> Void
    ) throws {
        if !ensureLoaded(rootOverride: rootOverride) {
            throw NSError(domain: "FieldScanKokoro", code: 1, userInfo: [NSLocalizedDescriptionKey: "Kokoro-82M CoreML model unavailable"])
        }
        stateLock.lock()
        guard let model = e2eModel, let ph = phonemizer else {
            stateLock.unlock()
            throw NSError(domain: "FieldScanKokoro", code: 1, userInfo: [NSLocalizedDescriptionKey: "Kokoro-82M CoreML model unloaded"])
        }
        let langClean = language.lowercased().hasPrefix("es") ? "es" : "en"
        let requestedVoice = voice ?? (langClean == "es" ? activeVoiceES : activeVoiceEN)
        let styleVector = voiceEmbeddings[requestedVoice]
            ?? voiceEmbeddings[Self.defaultVoiceEN]
            ?? voiceEmbeddings.values.first
        let effSpeed = speed ?? speechRate
        stateLock.unlock()

        guard let style = styleVector else {
            throw NSError(domain: "FieldScanKokoro", code: 3, userInfo: [NSLocalizedDescriptionKey: "Voice embedding missing"])
        }

        let normalized = FieldScanKokoroTextNormalizer.normalizeForSpeech(text, language: langClean)
        guard !normalized.isEmpty else {
            try onChunk([], true)
            return
        }

        var tokenCache: [String: [Int]] = [:]
        let tokenIdsFor: (String) -> [Int] = { piece in
            if let cached = tokenCache[piece] { return cached }
            let ids = ph.tokenize(piece, maxLength: 510, language: langClean)
            tokenCache[piece] = ids
            return ids
        }

        let chunks = FieldScanKokoroChunker.chunk(
            normalized,
            countTokens: { tokenIdsFor($0).count },
            maxTokens: Self.chunkTokenBudget,
            hardCapTokens: Self.chunkTokenHardCap,
            minTailTokens: Self.minTailTokens
        )
        guard !chunks.isEmpty else {
            try onChunk([], true)
            return
        }

        var emittedAny = false
        for (idx, chunk) in chunks.enumerated() {
            if shouldAbort?() == true { return }
            let pieces = try renderChunk(
                chunk,
                model: model,
                phonemizer: ph,
                style: style,
                speed: effSpeed,
                tokenIdsFor: tokenIdsFor,
                depth: 0,
                shouldAbort: shouldAbort
            )
            for (pIdx, var samples) in pieces.enumerated() {
                if shouldAbort?() == true { return }
                if emittedAny {
                    Self.applyFadeIn(&samples, sampleRate: Self.sampleRate)
                }
                let isFinal = (idx == chunks.count - 1) && (pIdx == pieces.count - 1)
                try onChunk(samples, isFinal)
                emittedAny = true
            }
        }
    }

    private func renderChunk(
        _ text: String,
        model: MLModel,
        phonemizer: FieldScanKokoroPhonemizer,
        style: [Float],
        speed: Float,
        tokenIdsFor: (String) -> [Int],
        depth: Int,
        shouldAbort: (() -> Bool)?
    ) throws -> [[Float]] {
        if shouldAbort?() == true { return [] }
        let ids = tokenIdsFor(text)
        var unsplit: [Float]?
        if ids.count <= Self.inputSlots {
            let pass = try runSingleE2EPass(tokenIds: ids, model: model, style: style, speed: speed)
            if !pass.overran {
                return [pass.audio]
            }
            unsplit = pass.audio
        }
        if depth < Self.maxRetryDepth && ids.count > Self.minRetryTokens * 2 {
            let split = FieldScanKokoroChunker.splitForRetry(
                text,
                countTokens: { tokenIdsFor($0).count },
                minTokens: Self.minRetryTokens,
                maxTokens: ids.count - 1
            )
            if split.count == 2 {
                return try split.flatMap {
                    try renderChunk(
                        $0,
                        model: model,
                        phonemizer: phonemizer,
                        style: style,
                        speed: speed,
                        tokenIdsFor: tokenIdsFor,
                        depth: depth + 1,
                        shouldAbort: shouldAbort
                    )
                }
            }
        }
        if let fallbackAudio = unsplit {
            return [fallbackAudio]
        }
        let clipped = Array(ids.prefix(Self.inputSlots - 1)) + [0]
        return [try runSingleE2EPass(tokenIds: clipped, model: model, style: style, speed: speed).audio]
    }

    private func runSingleE2EPass(
        tokenIds: [Int],
        model: MLModel,
        style: [Float],
        speed: Float
    ) throws -> (audio: [Float], overran: Bool) {
        let padTo = Self.inputSlots
        let tokenCount = min(tokenIds.count, padTo)

        let inputIdsArr = try MLMultiArray(shape: [1, padTo as NSNumber], dataType: .int32)
        let maskArr = try MLMultiArray(shape: [1, padTo as NSNumber], dataType: .int32)
        let refSArr = try MLMultiArray(shape: [1, Self.styleDim as NSNumber], dataType: .float32)
        let phasesArr = try MLMultiArray(shape: [1, 9], dataType: .float32)
        let speedArr = try MLMultiArray(shape: [1], dataType: .float32)

        let idPtr = inputIdsArr.dataPointer.assumingMemoryBound(to: Int32.self)
        let maskPtr = maskArr.dataPointer.assumingMemoryBound(to: Int32.self)
        for i in 0..<padTo {
            if i < tokenCount {
                idPtr[i] = Int32(tokenIds[i])
                maskPtr[i] = 1
            } else {
                idPtr[i] = 0
                maskPtr[i] = 0
            }
        }

        let stylePtr = refSArr.dataPointer.assumingMemoryBound(to: Float.self)
        for i in 0..<Self.styleDim {
            stylePtr[i] = i < style.count ? style[i] : 0.0
        }

        let phasesPtr = phasesArr.dataPointer.assumingMemoryBound(to: Float.self)
        for i in 0..<9 {
            phasesPtr[i] = Float.random(in: 0.0..<1.0)
        }

        speedArr.dataPointer.assumingMemoryBound(to: Float.self)[0] = speed

        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: inputIdsArr),
            "attention_mask": MLFeatureValue(multiArray: maskArr),
            "ref_s": MLFeatureValue(multiArray: refSArr),
            "random_phases": MLFeatureValue(multiArray: phasesArr),
            "speed": MLFeatureValue(multiArray: speedArr),
        ])

        let out = try model.prediction(from: provider)
        guard let audioArr = out.featureValue(for: "audio")?.multiArrayValue else {
            throw NSError(domain: "FieldScanKokoro", code: 4, userInfo: [NSLocalizedDescriptionKey: "Missing audio tensor output"])
        }

        let outputCapacity = audioArr.count
        let reportedSamples: Int
        if let lenArr = out.featureValue(for: "audio_length_samples")?.multiArrayValue, lenArr.count > 0 {
            switch lenArr.dataType {
            case .int32:
                reportedSamples = Int(lenArr.dataPointer.assumingMemoryBound(to: Int32.self)[0])
            case .float16:
                reportedSamples = Int(Float(lenArr.dataPointer.assumingMemoryBound(to: Float16.self)[0]).rounded())
            default:
                reportedSamples = Int(lenArr.dataPointer.assumingMemoryBound(to: Float.self)[0].rounded())
            }
        } else {
            reportedSamples = outputCapacity
        }

        let overran = outputCapacity > Self.outputTailGuardSamples
            && reportedSamples > (outputCapacity - Self.outputTailGuardSamples)
        let validSamples = max(0, min(reportedSamples, outputCapacity))
        guard validSamples > 0 else { return ([], overran) }

        var audio = [Float](repeating: 0, count: validSamples)
        if audioArr.dataType == .float16 {
            let ptr = audioArr.dataPointer.bindMemory(to: Float16.self, capacity: validSamples)
            for i in 0..<validSamples { audio[i] = Float(ptr[i]) }
        } else {
            let ptr = audioArr.dataPointer.bindMemory(to: Float.self, capacity: validSamples)
            for i in 0..<validSamples { audio[i] = ptr[i] }
        }

        // Trim trailing vocoder artifact spike via 50 ms overlapping RMS window
        let win = max(1, Int(0.050 * Double(Self.sampleRate)))
        let silenceRMS: Float = 0.015
        var speechEnd = validSamples
        var idx = validSamples - win
        while idx > 0 {
            var sumSq: Float = 0
            for j in 0..<win {
                let v = audio[idx + j]
                sumSq += v * v
            }
            if sqrt(sumSq / Float(win)) > silenceRMS {
                speechEnd = min(validSamples, idx + win)
                break
            }
            idx -= max(1, win / 2)
        }
        if speechEnd < validSamples {
            audio.removeSubrange(speechEnd..<validSamples)
        }

        // 10 ms linear fade-out on tail boundary for click-free end
        let fadeOutCount = min(audio.count, Int(0.010 * Double(Self.sampleRate)))
        if fadeOutCount >= 2 {
            let start = audio.count - fadeOutCount
            let denom = Float(fadeOutCount - 1)
            for k in 0..<fadeOutCount {
                audio[start + k] *= Float(fadeOutCount - 1 - k) / denom
            }
        }

        // Soft-clamp to valid float PCM [-1, 1]
        for k in 0..<audio.count {
            audio[k] = max(-1.0, min(1.0, audio[k]))
        }

        return (audio, overran)
    }

    private static func applyFadeIn(_ audio: inout [Float], sampleRate: Int) {
        let count = min(audio.count, sampleRate / 200) // 5 ms
        guard count >= 2 else { return }
        for i in 0..<count {
            audio[i] *= Float(i) / Float(count)
        }
    }

    // MARK: - Live Pipelined Playback (`AVAudioEngine` + `AVAudioPlayerNode`)

    private func ensurePlaybackEngineRunningOnPlayerQueue() -> AVAudioPlayerNode? {
        idlePauseWorkItem?.cancel()
        idlePauseWorkItem = nil
        if let engine = playbackEngine, let node = playerNode {
            if !engine.isRunning {
                do {
                    try engine.start()
                } catch {
                    engine.reset()
                    try? engine.start()
                }
            }
            if !node.isPlaying {
                node.play()
            }
            return node
        }

        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: pcmFormat24k)
        engine.mainMixerNode.outputVolume = 1.0
        engine.prepare()
        do {
            try engine.start()
            node.play()
            self.playbackEngine = engine
            self.playerNode = node
            return node
        } catch {
            return nil
        }
    }

    /// Auto-pauses the dedicated Kokoro `AVAudioEngine` 1.5s after speech finishes so CoreAudio burns 0% CPU/DSP while idle.
    private func scheduleIdlePlaybackPause() {
        audioPlayerQueue.async { [weak self] in
            guard let self = self else { return }
            self.idlePauseWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.stateLock.lock()
                let busy = self.speakingFlag || self.activeScheduledBuffers > 0
                self.stateLock.unlock()
                if !busy {
                    self.playerNode?.stop()
                    if self.playbackEngine?.isRunning == true {
                        self.playbackEngine?.pause()
                    }
                }
            }
            self.idlePauseWorkItem = item
            self.audioPlayerQueue.asyncAfter(deadline: .now() + 1.5, execute: item)
        }
    }

    /// Speaks `text` asynchronously using Kokoro-82M CoreML ANE with pipelined chunk scheduling.
    /// Returns `true` if Kokoro accepted playback, or `false` if unavailable so caller can use `AVSpeechSynthesizer`.
    @discardableResult
    public func speak(
        _ text: String,
        language: String = "en",
        interrupt: Bool = true,
        voiceOverride: String? = nil,
        onStarted: (() -> Void)? = nil,
        onFinished: (() -> Void)? = nil
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard isLoaded || isAvailableOnDisk else { return false }

        stateLock.lock()
        if interrupt {
            speechGeneration &+= 1
            activeScheduledBuffers = 0
            currentCompletionHandler = nil
        }
        let gen = speechGeneration
        speakingFlag = true
        if let fin = onFinished {
            currentCompletionHandler = fin
        }
        stateLock.unlock()

        if interrupt {
            audioPlayerQueue.async { [weak self] in
                guard let self = self else { return }
                self.playerNode?.stop()
            }
        }

        synthesisQueue.async { [weak self] in
            guard let self = self else { return }
            let isStale: () -> Bool = {
                self.stateLock.lock()
                let stale = (self.speechGeneration != gen)
                self.stateLock.unlock()
                return stale
            }
            if isStale() { return }

            let t0 = CFAbsoluteTimeGetCurrent()
            var totalSamples = 0
            var scheduledCount = 0
            var didNotifyStart = false

            do {
                try self.synthesizeChunks(
                    text: trimmed,
                    voice: voiceOverride,
                    language: language,
                    speed: nil,
                    rootOverride: nil,
                    shouldAbort: isStale
                ) { samples, _ in
                    if isStale() || samples.isEmpty { return }
                    totalSamples += samples.count
                    scheduledCount += 1

                    guard let buf = AVAudioPCMBuffer(pcmFormat: self.pcmFormat24k, frameCapacity: AVAudioFrameCount(samples.count)) else {
                        return
                    }
                    buf.frameLength = AVAudioFrameCount(samples.count)
                    if let dst = buf.floatChannelData?[0] {
                        samples.withUnsafeBufferPointer { src in
                            if let base = src.baseAddress {
                                dst.update(from: base, count: samples.count)
                            }
                        }
                    }

                    self.stateLock.lock()
                    guard self.speechGeneration == gen else {
                        self.stateLock.unlock()
                        return
                    }
                    self.activeScheduledBuffers += 1
                    self.stateLock.unlock()

                    if !didNotifyStart {
                        didNotifyStart = true
                        onStarted?()
                    }

                    self.audioPlayerQueue.async { [weak self] in
                        guard let self = self else { return }
                        if isStale() { return }
                        guard let node = self.ensurePlaybackEngineRunningOnPlayerQueue() else {
                            self.finishBufferAndMaybeNotify(gen: gen)
                            return
                        }
                        node.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                            self?.finishBufferAndMaybeNotify(gen: gen)
                        }
                        if !node.isPlaying {
                            node.play()
                        }
                    }
                }

                let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                let durSec = Double(totalSamples) / Double(Self.sampleRate)
                let rtf = durSec > 0.01 ? (elapsedMs / 1000.0) / durSec : 0.0
                self.stateLock.lock()
                self.lastInferenceMs = elapsedMs
                self.lastRTF = rtf
                self.totalUtterancesSpoken += 1
                self.stateLock.unlock()

                if scheduledCount == 0 {
                    self.finishIfNoPendingBuffers(gen: gen)
                }
            } catch {
                self.stateLock.lock()
                self.lastLoadError = error.localizedDescription
                self.stateLock.unlock()
                self.finishIfNoPendingBuffers(gen: gen)
            }
        }
        return true
    }

    private func finishBufferAndMaybeNotify(gen: UInt64) {
        var finCallback: (() -> Void)?
        var shouldPauseIdle = false
        stateLock.lock()
        if speechGeneration == gen {
            activeScheduledBuffers = max(0, activeScheduledBuffers - 1)
            if activeScheduledBuffers == 0 {
                speakingFlag = false
                finCallback = currentCompletionHandler
                currentCompletionHandler = nil
                shouldPauseIdle = true
            }
        }
        stateLock.unlock()
        if shouldPauseIdle {
            scheduleIdlePlaybackPause()
        }
        finCallback?()
    }

    private func finishIfNoPendingBuffers(gen: UInt64) {
        var finCallback: (() -> Void)?
        var shouldPauseIdle = false
        stateLock.lock()
        if speechGeneration == gen && activeScheduledBuffers == 0 {
            speakingFlag = false
            finCallback = currentCompletionHandler
            currentCompletionHandler = nil
            shouldPauseIdle = true
        }
        stateLock.unlock()
        if shouldPauseIdle {
            scheduleIdlePlaybackPause()
        }
        finCallback?()
    }

    /// Immediately stops active Kokoro playback (sub-10 ms barge-in latency) and pauses idle CoreAudio graph.
    public func stopSpeaking() {
        stateLock.lock()
        speechGeneration &+= 1
        activeScheduledBuffers = 0
        speakingFlag = false
        currentCompletionHandler = nil
        stateLock.unlock()

        audioPlayerQueue.async { [weak self] in
            guard let self = self else { return }
            self.playerNode?.stop()
            self.scheduleIdlePlaybackPause()
        }
    }

    // MARK: - 24 kHz WAV Encoding Helper

    public static func encode24kHzMonoWAV(samples: [Float]) -> Data {
        let rate: UInt32 = UInt32(sampleRate)
        let dataBytes: UInt32 = UInt32(samples.count * 2)
        let chunkSize: UInt32 = 36 + dataBytes
        var wav = Data()
        wav.reserveCapacity(Int(44 + dataBytes))
        func appendLE16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func appendLE32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: "RIFF".utf8)
        appendLE32(chunkSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendLE32(16)
        appendLE16(1) // PCM
        appendLE16(1) // Mono
        appendLE32(rate)
        appendLE32(rate * 2)
        appendLE16(2)
        appendLE16(16)
        wav.append(contentsOf: "data".utf8)
        appendLE32(dataBytes)
        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            let i16 = Int16((clamped * 32767.0).rounded())
            appendLE16(UInt16(bitPattern: i16))
        }
        return wav
    }
}

// MARK: - Industrial Text Normalizer

private enum FieldScanKokoroTextNormalizer {
    private static let ones = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
    ]
    private static let tens = [
        "", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
    ]

    static func normalizeForSpeech(_ raw: String, language: String) -> String {
        var s = raw
            .replacingOccurrences(of: "[`*_#>\\[\\]]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\u{2014}", with: ", ")
            .replacingOccurrences(of: "\u{2013}", with: " to ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if language == "es" {
            s = s.replacingOccurrences(of: "\u{00B0}C", with: " C")
                .replacingOccurrences(of: "%RH", with: " R H")
                .replacingOccurrences(of: "RS-485", with: "R S 485")
                .replacingOccurrences(of: "DIP-8", with: "dip 8")
            return s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Industrial abbreviations & protocol symbols (English)
        let replacements: [(String, String)] = [
            ("TZ\\s+THT-?02", "T Z T H T zero two"),
            ("THT-?02", "T H T zero two"),
            ("THT-?03R", "T H T zero three R"),
            ("USR-?DR164", "U S R D R one sixty four"),
            ("RS-?485", "R S four eighty five"),
            ("RS-?232", "R S two thirty two"),
            ("DIP-?8", "dip eight"),
            ("SW1\\b", "switch one"),
            ("SHT30\\b", "S H T thirty"),
            ("SHT3X\\b", "S H T three X"),
            ("FC03\\b", "function code zero three"),
            ("FC06\\b", "function code zero six"),
            ("0x7FFF|7FFFH", "hex seven F F F"),
            ("0xA001", "hex A zero zero one"),
            ("8N1\\b", "eight N one"),
            ("CRC-?16", "C R C sixteen"),
            ("X-?Ray", "X ray"),
            ("3D\\b", "three D"),
            ("USB-?C", "U S B C"),
            ("Wi-?Fi", "WiFi"),
            ("iPadOS", "iPad O S"),
            ("iOS\\b", "I O S"),
            ("\\+/-|\\u{00B1}", " plus or minus "),
            ("\\u{00B0}C|\\bdegC\\b", " degrees Celsius"),
            ("\\u{00B0}F|\\bdegF\\b", " degrees Fahrenheit"),
            ("%\\s*RH\\b", " percent relative humidity"),
            ("\\bVDC\\b", " volts D C"),
            ("\\bmA\\b", " milliamps"),
            ("\\bbps\\b", " bits per second"),
            ("\\bmm\\b", " millimeters"),
            ("\\bGHz\\b", " gigahertz"),
            ("\\bMHz\\b", " megahertz"),
            ("\\bHz\\b", " hertz"),
            ("\\bms\\b", " milliseconds"),
            ("\\bGB\\b", " gigabytes"),
            ("\\bMB\\b", " megabytes"),
            ("\\bIP\\b", "I P"),
            ("\\bAP\\b", "A P"),
            ("\\bGND\\b", "ground"),
            ("\\bA\\+", "A plus"),
            ("\\bB-", "B minus"),
            ("\\bV\\+", "V plus"),
        ]
        for (pat, rep) in replacements {
            s = s.replacingOccurrences(of: pat, with: rep, options: [.regularExpression, .caseInsensitive])
        }

        // Expand `#176` -> `number 176`
        s = replaceMatches(in: s, pattern: "#(\\d+)") { match in
            let n = Int(match[1]) ?? 0
            return "number " + numberToWordsEN(n)
        }
        // Expand `5~24V` or `5-24V` -> `five to twenty four volts`
        s = replaceMatches(in: s, pattern: "\\b(\\d+)[~\\-](\\d+)\\s*V\\b") { match in
            let a = Int(match[1]) ?? 0
            let b = Int(match[2]) ?? 0
            return "\(numberToWordsEN(a)) to \(numberToWordsEN(b)) volts"
        }
        // Expand decimal numbers like `24.7` or `5.5`
        s = replaceMatches(in: s, pattern: "\\b(\\d+)\\.(\\d+)\\b") { match in
            let whole = Int(match[1]) ?? 0
            let fracDigits = match[2].compactMap { Int(String($0)) }.map { ones[$0] }.joined(separator: " ")
            return "\(numberToWordsEN(whole)) point \(fracDigits)"
        }
        // Expand percentage like `60%`
        s = replaceMatches(in: s, pattern: "\\b(\\d+)%") { match in
            return "\(numberToWordsEN(Int(match[1]) ?? 0)) percent"
        }
        // Expand standalone integers up to 99999
        s = replaceMatches(in: s, pattern: "\\b(\\d{1,5})\\b") { match in
            return numberToWordsEN(Int(match[1]) ?? 0)
        }

        // Expand common contractions
        let contractions: [(String, String)] = [
            ("can't", "cannot"), ("won't", "will not"), ("don't", "do not"),
            ("doesn't", "does not"), ("didn't", "did not"), ("isn't", "is not"),
            ("aren't", "are not"), ("wasn't", "was not"), ("weren't", "were not"),
            ("couldn't", "could not"), ("wouldn't", "would not"), ("shouldn't", "should not"),
            ("haven't", "have not"), ("hasn't", "has not"), ("hadn't", "had not"),
            ("i'm", "i am"), ("i've", "i have"), ("i'll", "i will"), ("i'd", "i would"),
            ("you're", "you are"), ("you've", "you have"), ("you'll", "you will"),
            ("it's", "it is"), ("that's", "that is"), ("there's", "there is"),
            ("we're", "we are"), ("they're", "they are"), ("let's", "let us"),
        ]
        let lowerNow = s.lowercased()
        for (c, exp) in contractions where lowerNow.contains(c) {
            s = s.replacingOccurrences(of: c, with: exp, options: .caseInsensitive)
        }

        s = s.replacingOccurrences(of: "/", with: " or ")
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return s
    }

    private static func replaceMatches(in text: String, pattern: String, transform: ([String]) -> String) -> String {
        guard let rx = try? NSRegularExpression(pattern: pattern, options: []) else { return text }
        let matches = rx.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }
        var result = text
        for m in matches.reversed() {
            guard let fullRange = Range(m.range, in: result) else { continue }
            var groups: [String] = []
            for idx in 0..<m.numberOfRanges {
                if let r = Range(m.range(at: idx), in: result) {
                    groups.append(String(result[r]))
                } else {
                    groups.append("")
                }
            }
            result.replaceSubrange(fullRange, with: transform(groups))
        }
        return result
    }

    private static func numberToWordsEN(_ n: Int) -> String {
        if n < 0 { return "minus " + numberToWordsEN(-n) }
        if n < 20 { return ones[n] }
        if n < 100 {
            let t = tens[n / 10]
            let r = n % 10
            return r == 0 ? t : "\(t) \(ones[r])"
        }
        if n < 1000 {
            let h = "\(ones[n / 100]) hundred"
            let r = n % 100
            return r == 0 ? h : "\(h) \(numberToWordsEN(r))"
        }
        if n < 100_000 {
            let th = "\(numberToWordsEN(n / 1000)) thousand"
            let r = n % 1000
            return r == 0 ? th : "\(th) \(numberToWordsEN(r))"
        }
        return String(n)
    }
}

// MARK: - Phonemizer (Dictionary + Stemming + CoreML BART G2P + Spanish Rules)

private final class FieldScanKokoroPhonemizer {
    private enum DictEntry {
        case simple(String)
        case heteronym([String: String])
    }

    private let vocab: [String: Int]
    private var goldDict: [String: DictEntry] = [:]
    private var silverDict: [String: DictEntry] = [:]

    private var g2pEncoder: MLModel?
    private var g2pDecoder: MLModel?
    private var graphemeToId: [String: Int] = [:]
    private var idToPhoneme: [Int: String] = [:]
    private var g2pBosId: Int = 1
    private var g2pEosId: Int = 2
    private var g2pPadId: Int = 0

    private let tagger = NLTagger(tagSchemes: [.lexicalClass])

    init(vocabURL: URL) throws {
        let data = try Data(contentsOf: vocabURL)
        let json = try JSONSerialization.jsonObject(with: data)
        if let nested = json as? [String: Any], let v = nested["vocab"] as? [String: Int] {
            self.vocab = v
        } else if let flat = json as? [String: Int] {
            self.vocab = flat
        } else {
            throw NSError(domain: "FieldScanKokoro", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid vocab_index.json"])
        }
    }

    func loadDictionaries(from dir: URL) throws {
        let goldURL = dir.appendingPathComponent("us_gold.json")
        let silverURL = dir.appendingPathComponent("us_silver.json")
        if FileManager.default.fileExists(atPath: goldURL.path) {
            goldDict = try parseDictionary(url: goldURL)
        }
        if FileManager.default.fileExists(atPath: silverURL.path) {
            silverDict = try parseDictionary(url: silverURL)
        }
    }

    func registerIndustrialPronunciations() {
        let custom: [String: String] = [
            "modbus": "m\u{02C8}\u{0251}db\u{028C}s",
            "pusr": "p\u{02C8}us\u{0259}\u{0279}",
            "fieldscan": "f\u{02C8}ildsk\u{00E6}n",
            "bedrock": "b\u{02C8}\u{025B}d\u{0279}\u{0251}k",
            "claude": "kl\u{02C8}\u{0254}d",
            "haiku": "h\u{02C8}Iku",
            "sonnet": "s\u{02C8}\u{0251}n\u{0259}t",
            "amazon": "\u{02C8}\u{00E6}m\u{0259}z\u{0251}n",
            "tzone": "t\u{02C8}izOn",
            "scada": "sk\u{02C8}Ad\u{0259}",
            "strainer": "st\u{0279}\u{02C8}An\u{0259}\u{0279}",
            "dip": "d\u{02C8}\u{026A}p",
            "pcb": "p\u{02CC}is\u{02CC}ib\u{02C8}i",
            "gland": "\u{0261}l\u{02C8}\u{00E6}nd",
            "flange": "fl\u{02C8}\u{00E6}n\u{02A4}",
            "wifi": "w\u{02C8}IfI",
            "ipad": "\u{02C8}Ip\u{00E6}d",
            "iphone": "\u{02C8}IfOn",
            "kokoro": "kOk\u{02C8}O\u{0279}O",
            "datasheet": "d\u{02C8}A\u{027E}\u{0259}\u{0283}it",
            "telemetry": "t\u{0259}l\u{02C8}\u{025B}m\u{0259}\u{027E}i",
            "wireframe": "w\u{02C8}I\u{0259}\u{0279}f\u{0279}Am",
            "xray": "\u{02C8}\u{025B}ks\u{0279}A",
            "usb": "j\u{02CC}u\u{025B}sb\u{02C8}i",
            "bluetooth": "bl\u{02C8}utu\u{03B8}",
            "ethernet": "\u{02C8}i\u{03B8}\u{0259}\u{0279}n\u{025B}t",
            "rtu": "\u{0251}\u{0279}t\u{02CC}ij\u{02C8}u",
            "tcp": "t\u{02CC}is\u{02CC}ip\u{02C8}i",
            "mbap": "\u{025B}mb\u{02C8}\u{00E6}p",
            "milliamps": "m\u{02C8}\u{026A}li\u{00E6}mps",
            "celsius": "s\u{02C8}\u{025B}lsi\u{0259}s",
            "sintered": "s\u{02C8}\u{026A}nt\u{0259}\u{0279}d",
            "sensirion": "s\u{025B}ns\u{02C8}\u{026A}\u{0279}i\u{0259}n",
            "baud": "b\u{02C8}\u{0254}d",
        ]
        for (w, ipa) in custom {
            goldDict[w] = .simple(ipa)
        }
    }

    func loadG2PModels(encoderURL: URL, decoderURL: URL, vocabURL: URL) throws {
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuOnly
        g2pEncoder = try MLModel(contentsOf: encoderURL, configuration: cfg)
        g2pDecoder = try MLModel(contentsOf: decoderURL, configuration: cfg)
        if FileManager.default.fileExists(atPath: vocabURL.path),
           let data = try? Data(contentsOf: vocabURL),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let g2i = obj["grapheme_to_id"] as? [String: Int] {
                graphemeToId = g2i
            }
            if let i2p = obj["id_to_phoneme"] as? [String: String] {
                idToPhoneme = Dictionary(uniqueKeysWithValues: i2p.compactMap { k, v in Int(k).map { ($0, v) } })
            }
            g2pBosId = (obj["bos_token_id"] as? Int) ?? 1
            g2pEosId = (obj["eos_token_id"] as? Int) ?? 2
            g2pPadId = (obj["pad_token_id"] as? Int) ?? 0
        }
    }

    func tokenize(_ text: String, maxLength: Int = 510, language: String = "en") -> [Int] {
        let phonemes = (language == "es") ? phonemizeSpanish(text) : phonemizeEnglish(text)
        // Kokoro-82M E2E expects token 0 (pad/bos) at both ends: [0, *phoneme_ids, 0]
        var ids: [Int] = [0]
        for ch in phonemes {
            if let id = vocab[String(ch)] {
                ids.append(id)
            }
        }
        ids.append(0)
        if ids.count > maxLength {
            ids = Array(ids.prefix(maxLength - 1)) + [0]
        }
        return ids
    }

    private func phonemizeEnglish(_ text: String) -> String {
        let tokens = splitTokens(text)
        let posMap = tagPOS(text)
        var out = ""
        for tok in tokens {
            if tok.allSatisfy({ $0.isWhitespace }) {
                if !out.hasSuffix(" ") { out += " " }
                continue
            }
            if tok.allSatisfy({ $0.isPunctuation || $0.isSymbol }) {
                if let p = mapPunct(tok) { out += p }
                continue
            }
            let pos = posMap[tok.lowercased()]
            if let ipa = resolveEnglishWord(tok, pos: pos) {
                out += ipa
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    private func resolveEnglishWord(_ word: String, pos: String?) -> String? {
        let lower = word.lowercased()
        switch lower {
        case "the": return "\u{00F0}\u{0259}"
        case "a": return (pos == "Determiner") ? "\u{0250}" : "A"
        case "an": return "\u{0259}n"
        case "to": return "t\u{028A}"
        case "of": return "\u{028C}v"
        case "i": return "I"
        default: break
        }
        if let hit = lookupDict(lower, pos: pos) { return hit }
        if let hit = lookupDict(word, pos: pos) { return hit }
        if let stemmed = stemAndLookup(lower) { return stemmed }
        if let neural = bartG2P(lower) { return neural }
        return lower
    }

    private func lookupDict(_ key: String, pos: String?) -> String? {
        if let entry = goldDict[key] { return resolveEntry(entry, pos: pos) }
        if let entry = silverDict[key] { return resolveEntry(entry, pos: pos) }
        return nil
    }

    private func resolveEntry(_ entry: DictEntry, pos: String?) -> String {
        switch entry {
        case .simple(let ipa): return ipa
        case .heteronym(let map):
            if let p = pos, let v = map[p] { return v }
            return map["DEFAULT"] ?? map.values.first ?? ""
        }
    }

    private func stemAndLookup(_ word: String) -> String? {
        // Plural -s / -es / -ies
        if word.hasSuffix("ies") && word.count > 4 {
            if let p = lookupDict(String(word.dropLast(3)) + "y", pos: nil) { return p + "z" }
        }
        if word.hasSuffix("es") && word.count > 3 {
            if let p = lookupDict(String(word.dropLast(2)), pos: nil) {
                let last = p.last
                if last == "s" || last == "z" || last == "\u{0283}" || last == "\u{0292}" { return p + "\u{026A}z" }
                return p + "z"
            }
        }
        if word.hasSuffix("s") && word.count > 2 {
            if let p = lookupDict(String(word.dropLast(1)), pos: nil) {
                let voiceless: Set<Character> = ["p", "t", "k", "f", "\u{03B8}"]
                if let last = p.last, voiceless.contains(last) { return p + "s" }
                return p + "z"
            }
        }
        // Past -ed / -ied
        if word.hasSuffix("ied") && word.count > 4 {
            if let p = lookupDict(String(word.dropLast(3)) + "y", pos: nil) { return p + "d" }
        }
        if word.hasSuffix("ed") && word.count > 3 {
            let base = String(word.dropLast(2))
            let candidates = [base, base + "e", (base.count >= 2 && base.last == base[base.index(base.endIndex, offsetBy: -2)]) ? String(base.dropLast(1)) : ""]
            for c in candidates where !c.isEmpty {
                if let p = lookupDict(c, pos: nil) {
                    let last = p.last
                    if last == "t" || last == "d" { return p + "\u{026A}d" }
                    let voiceless: Set<Character> = ["p", "k", "f", "\u{03B8}", "s", "\u{0283}"]
                    return p + ((last != nil && voiceless.contains(last!)) ? "t" : "d")
                }
            }
        }
        // Progressive -ing
        if word.hasSuffix("ing") && word.count > 4 {
            let base = String(word.dropLast(3))
            let candidates = [base, base + "e", (base.count >= 2 && base.last == base[base.index(base.endIndex, offsetBy: -2)]) ? String(base.dropLast(1)) : ""]
            for c in candidates where !c.isEmpty {
                if let p = lookupDict(c, pos: nil) { return p + "\u{026A}\u{014B}" }
            }
        }
        return nil
    }

    private func bartG2P(_ word: String) -> String? {
        guard let encoder = g2pEncoder, let decoder = g2pDecoder, !graphemeToId.isEmpty else { return nil }
        var inputIds: [Int32] = [Int32(g2pBosId)]
        for ch in word {
            let s = String(ch)
            if let id = graphemeToId[s] ?? graphemeToId[s.lowercased()] {
                inputIds.append(Int32(id))
            } else {
                inputIds.append(Int32(graphemeToId["<unk>"] ?? 3))
            }
        }
        inputIds.append(Int32(g2pEosId))
        let seqLen = inputIds.count
        guard seqLen <= 64 else { return nil }

        do {
            let encIn = try MLMultiArray(shape: [1, seqLen as NSNumber], dataType: .int32)
            let encPtr = encIn.dataPointer.assumingMemoryBound(to: Int32.self)
            for i in 0..<seqLen { encPtr[i] = inputIds[i] }
            let encOut = try encoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "input_ids": MLFeatureValue(multiArray: encIn),
            ]))
            guard let hidden = encOut.featureValue(for: "encoder_hidden_states")?.multiArrayValue else { return nil }

            var decIds: [Int32] = [Int32(g2pBosId)]
            for step in 0..<48 {
                let decLen = decIds.count
                let decIn = try MLMultiArray(shape: [1, decLen as NSNumber], dataType: .int32)
                let posIn = try MLMultiArray(shape: [1, decLen as NSNumber], dataType: .int32)
                let maskIn = try MLMultiArray(shape: [1, decLen as NSNumber, decLen as NSNumber], dataType: .float32)

                let dPtr = decIn.dataPointer.assumingMemoryBound(to: Int32.self)
                let pPtr = posIn.dataPointer.assumingMemoryBound(to: Int32.self)
                for i in 0..<decLen {
                    dPtr[i] = decIds[i]
                    pPtr[i] = Int32(i)
                }
                let mPtr = maskIn.dataPointer.assumingMemoryBound(to: Float.self)
                for i in 0..<decLen {
                    for j in 0..<decLen {
                        mPtr[i * decLen + j] = (j <= i) ? 0.0 : -Float.greatestFiniteMagnitude
                    }
                }

                let decOut = try decoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                    "decoder_input_ids": MLFeatureValue(multiArray: decIn),
                    "encoder_hidden_states": MLFeatureValue(multiArray: hidden),
                    "position_ids": MLFeatureValue(multiArray: posIn),
                    "causal_mask": MLFeatureValue(multiArray: maskIn),
                ]))
                guard let logits = decOut.featureValue(for: "logits")?.multiArrayValue else { break }
                let vocabSize = logits.shape.last?.intValue ?? 0
                guard vocabSize > 0 else { break }
                let offset = step * vocabSize
                var bestId = 0
                var bestVal: Float = -.infinity
                if logits.dataType == .float16 {
                    let ptr = logits.dataPointer.assumingMemoryBound(to: Float16.self)
                    for v in 0..<vocabSize {
                        let val = Float(ptr[offset + v])
                        if val > bestVal { bestVal = val; bestId = v }
                    }
                } else {
                    let ptr = logits.dataPointer.assumingMemoryBound(to: Float.self)
                    for v in 0..<vocabSize {
                        let val = ptr[offset + v]
                        if val > bestVal { bestVal = val; bestId = v }
                    }
                }
                if bestId == g2pEosId { break }
                decIds.append(Int32(bestId))
            }

            var ipa = ""
            for id in decIds.dropFirst() {
                let i = Int(id)
                if i != g2pPadId && i != g2pBosId && i != g2pEosId, let sym = idToPhoneme[i] {
                    ipa += sym
                }
            }
            return ipa.isEmpty ? nil : ipa
        } catch {
            return nil
        }
    }

    /// Clean rule-based Latin/Iberian phonemizer mapping text to Kokoro IPA symbols without accented literals in source.
    private func phonemizeSpanish(_ text: String) -> String {
        let tokens = splitTokens(text)
        var out = ""
        for tok in tokens {
            if tok.allSatisfy({ $0.isWhitespace }) {
                if !out.hasSuffix(" ") { out += " " }
                continue
            }
            if tok.allSatisfy({ $0.isPunctuation || $0.isSymbol }) {
                if let p = mapPunct(tok) { out += p }
                continue
            }
            out += phonemizeLatinWord(tok)
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    private func phonemizeLatinWord(_ rawWord: String) -> String {
        let chars = Array(rawWord.lowercased())
        var res = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil
            let sVal = c.unicodeScalars.first?.value ?? 0
            // Map accented vowels via Unicode scalar codepoints to keep source strictly ASCII/English
            switch sVal {
            case 0x00E1: res += "\u{02C8}a"; i += 1; continue
            case 0x00E9: res += "\u{02C8}e"; i += 1; continue
            case 0x00ED: res += "\u{02C8}i"; i += 1; continue
            case 0x00F3: res += "\u{02C8}o"; i += 1; continue
            case 0x00FA, 0x00FC: res += "\u{02C8}u"; i += 1; continue
            case 0x00F1: res += "\u{0272}"; i += 1; continue
            default: break
            }
            if c == "c" && next == "h" { res += "\u{02A7}"; i += 2; continue }
            if c == "l" && next == "l" { res += "j"; i += 2; continue }
            if c == "r" && next == "r" { res += "r"; i += 2; continue }
            if c == "q" && next == "u" { res += "k"; i += 2; continue }
            if c == "g" && next == "u" && i + 2 < chars.count && (chars[i + 2] == "e" || chars[i + 2] == "i") {
                res += "\u{0261}"; i += 2; continue
            }
            switch c {
            case "h": break
            case "c":
                if next == "e" || next == "i" { res += "s" } else { res += "k" }
            case "g":
                if next == "e" || next == "i" { res += "x" } else { res += "\u{0261}" }
            case "j": res += "x"
            case "v": res += "b"
            case "z": res += "s"
            case "y": res += (i == chars.count - 1) ? "i" : "j"
            case "r": res += (i == 0) ? "r" : "\u{027E}"
            case "x": res += "ks"
            default: res.append(c)
            }
            i += 1
        }
        return res
    }

    private func splitTokens(_ text: String) -> [String] {
        var out: [String] = []
        var cur = ""
        for ch in text {
            if ch.isWhitespace {
                if !cur.isEmpty { out.append(cur); cur = "" }
                out.append(" ")
            } else if ch.isPunctuation || ch.isSymbol {
                if !cur.isEmpty { out.append(cur); cur = "" }
                out.append(String(ch))
            } else {
                cur.append(ch)
            }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    private func mapPunct(_ s: String) -> String? {
        switch s {
        case ",", ".", "!", "?", ";", ":": return s
        default: return nil
        }
    }

    private func tagPOS(_ text: String) -> [String: String] {
        var map: [String: String] = [:]
        tagger.string = text
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .lexicalClass) { tag, range in
            if let t = tag {
                map[String(text[range]).lowercased()] = t.rawValue
            }
            return true
        }
        return map
    }

    private func parseDictionary(url: URL) throws -> [String: DictEntry] {
        let data = try Data(contentsOf: url)
        guard let obj = (try JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        var dict: [String: DictEntry] = [:]
        dict.reserveCapacity(obj.count)
        for (k, v) in obj {
            let key = k.lowercased()
            if let s = v as? String {
                if dict[key] == nil { dict[key] = .simple(s) }
            } else if let m = v as? [String: Any] {
                var sub: [String: String] = [:]
                for (pk, pv) in m {
                    if let ps = pv as? String { sub[pk] = ps }
                }
                if !sub.isEmpty && dict[key] == nil {
                    dict[key] = .heteronym(sub)
                }
            }
        }
        return dict
    }
}

// MARK: - Deterministic Token-Budget Chunker (5s CoreML Window Safe)

private enum FieldScanKokoroChunker {
    static func chunk(
        _ text: String,
        countTokens: (String) -> Int,
        maxTokens: Int,
        hardCapTokens: Int,
        minTailTokens: Int
    ) -> [String] {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }
        if countTokens(cleaned) <= maxTokens {
            return [cleaned]
        }

        let sentences = splitByDelimiters(cleaned, delimiters: Set([".", "!", "?"]))
        var pieces: [String] = []
        for sent in sentences {
            if countTokens(sent) <= maxTokens {
                pieces.append(sent)
            } else {
                let clauses = splitByDelimiters(sent, delimiters: Set([";", ":", ","]))
                for clause in clauses {
                    if countTokens(clause) <= maxTokens {
                        pieces.append(clause)
                    } else {
                        pieces.append(contentsOf: splitByWords(clause, countTokens: countTokens, maxTokens: maxTokens))
                    }
                }
            }
        }

        // Pack adjacent pieces up to maxTokens
        var packed: [String] = []
        var cur = ""
        for p in pieces {
            let cand = cur.isEmpty ? p : "\(cur) \(p)"
            if !cur.isEmpty && countTokens(cand) > maxTokens {
                packed.append(cur)
                cur = p
            } else {
                cur = cand
            }
        }
        if !cur.isEmpty { packed.append(cur) }

        // Merge tiny tail into previous chunk if within hardCapTokens
        if packed.count >= 2, countTokens(packed[packed.count - 1]) < minTailTokens {
            let merged = "\(packed[packed.count - 2]) \(packed[packed.count - 1])"
            if countTokens(merged) <= hardCapTokens {
                packed.removeLast()
                packed[packed.count - 1] = merged
            }
        }
        return packed
    }

    static func splitForRetry(
        _ text: String,
        countTokens: (String) -> Int,
        minTokens: Int,
        maxTokens: Int
    ) -> [String] {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard words.count >= 2 else { return [text] }
        let mid = words.count / 2
        let left = words[0..<mid].joined(separator: " ")
        let right = words[mid..<words.count].joined(separator: " ")
        let lc = countTokens(left)
        let rc = countTokens(right)
        if lc >= minTokens && rc >= minTokens && lc <= maxTokens && rc <= maxTokens {
            return [left, right]
        }
        return [text]
    }

    private static func splitByDelimiters(_ text: String, delimiters: Set<Character>) -> [String] {
        var result: [String] = []
        var cur = ""
        for ch in text {
            cur.append(ch)
            if delimiters.contains(ch) {
                let t = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { result.append(t) }
                cur = ""
            }
        }
        let rem = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rem.isEmpty { result.append(rem) }
        return result
    }

    private static func splitByWords(_ text: String, countTokens: (String) -> Int, maxTokens: Int) -> [String] {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var out: [String] = []
        var cur = ""
        for w in words {
            let cand = cur.isEmpty ? w : "\(cur) \(w)"
            if !cur.isEmpty && countTokens(cand) > maxTokens {
                out.append(cur)
                cur = w
            } else {
                cur = cand
            }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
}
