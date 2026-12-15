// Voiceprint embedding engine (ECAPA-TDNN / SpeechBrain, converted to CoreML).
// Preprocessing matches SpeechBrain's Fbank (80 mels, 25ms window, 10ms hop)
// + sentence mean normalization; inference runs on-device via CoreML.

import Foundation
import CoreML
import Accelerate
import Darwin

final class VoiceprintEngine {
    static let sampleRate = 16000
    static let inputSamples = 31840        // 199 * 160 -> produces exactly 200 FFT frames (2s window)
    static let frameCount = 200
    static let fftSize = 400
    static let hopSize = 160
    static let bins = 201
    static let melCount = 80
    static let embeddingDim = 192

    private let model: MLModel
    private let window: [Float]
    private let melMatrix: [Float]         // [melCount][bins]
    private let dftMatrix: [Float]         // [fftSize][2 * bins] (cos columns then sin columns)

    static func bundled(modelURL: URL? = nil, fbankURL: URL? = nil) -> VoiceprintEngine? {
        let mURL = modelURL ?? Bundle.main.url(forResource: "EcapaEmbedding", withExtension: "mlmodelc")
        let fURL = fbankURL ?? Bundle.main.url(forResource: "voiceprint_fbank", withExtension: "bin")
        guard let m = mURL, let f = fURL else { return nil }
        return VoiceprintEngine(modelURL: m, fbankURL: f)
    }

    init?(modelURL: URL, fbankURL: URL) {
        let config = MLModelConfiguration()
        config.computeUnits = .all
        guard let loadedModel = try? MLModel(contentsOf: modelURL, configuration: config) else {
            AppLog.log("voiceprint model load failed: \(modelURL.path)")
            return nil
        }
        guard let raw = try? Data(contentsOf: fbankURL) else {
            AppLog.log("voiceprint fbank table missing: \(fbankURL.path)")
            return nil
        }
        let expectedCount = VoiceprintEngine.fftSize + VoiceprintEngine.melCount * VoiceprintEngine.bins
        guard raw.count == expectedCount * MemoryLayout<Float>.size else {
            AppLog.log("voiceprint fbank table has unexpected size \(raw.count)")
            return nil
        }
        var floats = [Float](repeating: 0, count: expectedCount)
        raw.withUnsafeBytes { buf in
            for i in 0..<expectedCount {
                floats[i] = buf.loadUnaligned(fromByteOffset: i * 4, as: Float.self)
            }
        }
        self.window = Array(floats[0..<VoiceprintEngine.fftSize])
        self.melMatrix = Array(floats[VoiceprintEngine.fftSize...])

        let fftN = VoiceprintEngine.fftSize
        let bins = VoiceprintEngine.bins
        let cols = bins * 2
        var matrix = [Float](repeating: 0, count: fftN * cols)
        let twoPiOverN = 2.0 * Double.pi / Double(fftN)
        for n in 0..<fftN {
            let row = n * cols
            for k in 0..<bins {
                let angle = -twoPiOverN * Double(k * n)
                matrix[row + k] = Float(cos(angle))
                matrix[row + bins + k] = Float(sin(angle))
            }
        }
        self.dftMatrix = matrix
        self.model = loadedModel
    }

    // MARK: - Public API

    func embedding(pcm16: Data) -> [Float]? {
        let n = min(pcm16.count / 2, VoiceprintEngine.inputSamples)
        var samples = [Float](repeating: 0, count: VoiceprintEngine.inputSamples)
        pcm16.withUnsafeBytes { buf in
            for i in 0..<n {
                let raw = buf.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                samples[i] = Float(Int16(littleEndian: raw)) / 32768.0
            }
        }
        return embedding(samples: samples)
    }

    func embedding(samples input: [Float]) -> [Float]? {
        var samples = [Float](repeating: 0, count: VoiceprintEngine.inputSamples)
        let n = min(input.count, VoiceprintEngine.inputSamples)
        if n > 0 {
            samples.replaceSubrange(0..<n, with: input[0..<n])
        }
        guard let features = computeFbank(samples) else { return nil }
        return runModel(features)
    }

    // MARK: - Fbank (matches SpeechBrain Fbank + InputNormalization(mean only))

    func computeFbank(_ samples: [Float]) -> [Float]? {
        let fftN = VoiceprintEngine.fftSize
        let hop = VoiceprintEngine.hopSize
        let frames = VoiceprintEngine.frameCount
        let bins = VoiceprintEngine.bins
        let mels = VoiceprintEngine.melCount
        let pad = fftN / 2

        var padded = [Float](repeating: 0, count: samples.count + fftN)
        padded.replaceSubrange(pad..<(pad + samples.count), with: samples)

        let cols = bins * 2
        var framesWindowed = [Float](repeating: 0, count: frames * fftN)
        padded.withUnsafeBufferPointer { p in
            framesWindowed.withUnsafeMutableBufferPointer { out in
                for frame in 0..<frames {
                    let src = p.baseAddress! + frame * hop
                    let dst = out.baseAddress! + frame * fftN
                    vDSP_vmul(src, 1, window, 1, dst, 1, vDSP_Length(fftN))
                }
            }
        }

        var dftOut = [Float](repeating: 0, count: frames * cols)
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans,
                    Int32(frames), Int32(cols), Int32(fftN),
                    1.0, framesWindowed, Int32(fftN),
                    dftMatrix, Int32(cols),
                    0.0, &dftOut, Int32(cols))

        var power = [Float](repeating: 0, count: bins)
        var fbank = [Float](repeating: 0, count: frames * mels)
        var globalMax: Float = -Float.greatestFiniteMagnitude

        for frame in 0..<frames {
            let row = frame * cols
            for k in 0..<bins {
                let re = dftOut[row + k]
                let im = dftOut[row + bins + k]
                power[k] = re * re + im * im
            }
            melMatrix.withUnsafeBufferPointer { melPtr in
                for m in 0..<mels {
                    var dot: Float = 0
                    vDSP_dotpr(power, 1, melPtr.baseAddress! + m * bins, 1, &dot, vDSP_Length(bins))
                    let v = 10.0 * log10f(max(dot, 1e-10))
                    fbank[frame * mels + m] = v
                    if v > globalMax { globalMax = v }
                }
            }
        }

        let floor = globalMax - 80.0
        let frameF = Float(frames)
        for m in 0..<mels {
            var sum: Float = 0
            for frame in 0..<frames {
                let idx = frame * mels + m
                let clamped = max(fbank[idx], floor)
                fbank[idx] = clamped
                sum += clamped
            }
            let mean = sum / frameF
            for frame in 0..<frames {
                fbank[frame * mels + m] -= mean
            }
        }
        return fbank
    }

    // MARK: - CoreML inference

    private func runModel(_ features: [Float]) -> [Float]? {
        // The converted CoreML model uses Float16 multi-array inputs/outputs.
        guard let input = try? MLMultiArray(shape: [1, NSNumber(value: VoiceprintEngine.frameCount),
                                                     NSNumber(value: VoiceprintEngine.melCount)],
                                            dataType: .float16) else { return nil }
        let count = VoiceprintEngine.frameCount * VoiceprintEngine.melCount
        let dst = input.dataPointer.bindMemory(to: Float16.self, capacity: count)
        features.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                for i in 0..<count { dst[i] = Float16(base[i]) }
            }
        }
        guard let provider = try? MLDictionaryFeatureProvider(
            dictionary: ["fbank": MLFeatureValue(multiArray: input)]) else { return nil }
        guard let output = try? model.prediction(from: provider),
              let multi = output.featureValue(for: "embedding")?.multiArrayValue else {
            return nil
        }
        let dim = VoiceprintEngine.embeddingDim
        guard multi.count == dim else { return nil }
        var vector = [Float](repeating: 0, count: dim)
        if multi.dataType == .float16 {
            let src = multi.dataPointer.bindMemory(to: Float16.self, capacity: dim)
            for i in 0..<dim { vector[i] = Float(src[i]) }
        } else if multi.dataType == .double {
            let src = multi.dataPointer.bindMemory(to: Double.self, capacity: dim)
            for i in 0..<dim { vector[i] = Float(src[i]) }
        } else {
            let src = multi.dataPointer.bindMemory(to: Float.self, capacity: dim)
            for i in 0..<dim { vector[i] = src[i] }
        }
        var norm: Float = 0
        vDSP_svesq(vector, 1, &norm, vDSP_Length(dim))
        norm = sqrtf(norm)
        guard norm > 1e-8 else { return nil }
        for i in 0..<dim { vector[i] /= norm }
        return vector
    }
}

func voiceprintCosine(_ a: [Float], _ b: [Float]) -> Float {
    guard a.count == b.count, !a.isEmpty else { return -1 }
    var dot: Float = 0
    vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
    return dot
}

func voiceprintAverage(_ vectors: [[Float]]) -> [Float]? {
    guard let first = vectors.first else { return nil }
    let dim = first.count
    var sum = [Float](repeating: 0, count: dim)
    for v in vectors where v.count == dim {
        for i in 0..<dim { sum[i] += v[i] }
    }
    var norm: Float = 0
    vDSP_svesq(sum, 1, &norm, vDSP_Length(dim))
    norm = sqrtf(norm)
    guard norm > 1e-8 else { return nil }
    for i in 0..<dim { sum[i] /= norm }
    return sum
}

// MARK: - Live speaker gate

/// Buffers live 16k PCM frames while the speaker is unverified, runs on-device
/// ECAPA verification, forwards audio only when the enrolled owner is speaking,
/// and periodically re-verifies during the call to re-lock if someone else talks.
final class VoiceprintGate {
    var onVerifying: (() -> Void)?
    var onVerified: (() -> Void)?
    var onRejected: ((Float) -> Void)?

    private let engine: VoiceprintEngine
    private let template: [Float]
    private let threshold: Float
    private let lock = NSLock()
    private let verifyQueue = DispatchQueue(label: "cncontrol.voiceprint.verify", qos: .userInitiated)

    private var enabled = true
    private var token = 0
    private var verified = false
    private var verifying = false
    private var pending = Data()
    private var outbox = Data()
    private var watch = Data()
    private var voicedSamples = 0
    private var silenceSamples = 0
    private var watchNewSamples = 0
    private var isSpeaking = false
    private var nextWatchVerifyAt: TimeInterval = 0
    private var lastRejectNotify: TimeInterval = 0

    private let frameRate = 16000
    private let minVerifyVoicedSamples = 31840       // ~2.0 s of voiced speech before first check
    private let minShortVoicedSamples = 12800        // allow ~0.8 s if the utterance ends early
    private let silenceGapSamples = 7200             // 0.45 s pause ends an utterance
    private let speechRmsThreshold: Float = 0.012
    private let maxPendingBytes = 16000 * 2 * 6      // keep at most 6 s to flush

    init(engine: VoiceprintEngine, template: [Float], threshold: Float = 0.35) {
        self.engine = engine
        self.template = template
        self.threshold = threshold
    }

    func disable() {
        lock.lock()
        enabled = false
        token += 1
        verified = false
        verifying = false
        pending.removeAll(keepingCapacity: true)
        outbox.removeAll(keepingCapacity: true)
        watch.removeAll(keepingCapacity: true)
        voicedSamples = 0
        silenceSamples = 0
        watchNewSamples = 0
        isSpeaking = false
        lock.unlock()
    }

    func notifySilence() {
        lock.lock()
        if verified || verifying || !pending.isEmpty || !watch.isEmpty || voicedSamples > 0 {
            token += 1
            verified = false
            verifying = false
            pending.removeAll(keepingCapacity: true)
            outbox.removeAll(keepingCapacity: true)
            watch.removeAll(keepingCapacity: true)
            voicedSamples = 0
            silenceSamples = 0
            watchNewSamples = 0
            isSpeaking = false
        }
        lock.unlock()
    }

    private func resetLocked() {
        verified = false
        verifying = false
        pending.removeAll(keepingCapacity: true)
        outbox.removeAll(keepingCapacity: true)
        watch.removeAll(keepingCapacity: true)
        voicedSamples = 0
        silenceSamples = 0
        watchNewSamples = 0
        isSpeaking = false
    }

    private func isSpeechFrame(_ data: Data) -> Bool {
        let count = min(data.count / 2, 320)
        guard count > 0 else { return false }
        var sumSq = 0.0
        data.withUnsafeBytes { buf in
            for i in 0..<count {
                let raw = buf.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                let v = Double(Int16(littleEndian: raw)) / 32768.0
                sumSq += v * v
            }
        }
        let rms = sqrt(sumSq / Double(count))
        return rms > Double(speechRmsThreshold)
    }

    private func appendPending(_ frame: Data) {
        if pending.count + frame.count <= maxPendingBytes {
            pending.append(frame)
        }
    }

    private func analysisAudio(_ data: Data) -> Data {
        let wanted = VoiceprintEngine.inputSamples * 2
        if data.count >= wanted {
            return data.prefix(wanted)
        }
        var out = Data(data)
        out.append(Data(count: wanted - out.count))
        return out
    }

    /// Called on the audio send queue every 20 ms. Returns audio to forward, or nil to drop it.
    func process(frame: Data) -> Data? {
        lock.lock()
        if !enabled {
            lock.unlock()
            return frame
        }
        let samples = frame.count / 2
        let speech = isSpeechFrame(frame)

        if verified {
            if speech {
                silenceSamples = 0
            } else {
                silenceSamples += samples
            }
            if silenceSamples >= silenceGapSamples {
                // End of utterance / noticeable pause: re-lock so the next utterance
                // must be verified again before any of it is forwarded.
                watch.removeAll(keepingCapacity: true)
                watchNewSamples = 0
                verified = false
                verifying = false
                pending.removeAll(keepingCapacity: true)
                outbox.removeAll(keepingCapacity: true)
                voicedSamples = 0
                isSpeaking = false
                token += 1
                lock.unlock()
                return frame
            }
            watch.append(frame)
            watchNewSamples += samples
            let maxWatchBytes = VoiceprintEngine.inputSamples * 2
            if watch.count > maxWatchBytes {
                watch.removeFirst(watch.count - maxWatchBytes)
            }
            if !verifying && watchNewSamples >= 24000
                && ProcessInfo.processInfo.systemUptime >= nextWatchVerifyAt {
                startVerifyLocked(data: watch, mode: .watch)
            }
            if !outbox.isEmpty {
                outbox.append(frame)
                let payload = outbox
                outbox.removeAll(keepingCapacity: true)
                lock.unlock()
                return payload
            }
            lock.unlock()
            return frame
        }

        // Locked: collect an utterance, verify, then flush it only if it is the owner.
        if speech {
            isSpeaking = true
            silenceSamples = 0
            appendPending(frame)
            voicedSamples += samples
        } else if isSpeaking {
            silenceSamples += samples
            if silenceSamples <= silenceGapSamples {
                appendPending(frame)
            } else if !verifying {
                if voicedSamples >= minShortVoicedSamples {
                    startVerifyLocked(data: pending, mode: .unlock)
                } else {
                    pending.removeAll(keepingCapacity: true)
                    voicedSamples = 0
                    silenceSamples = 0
                    isSpeaking = false
                }
            }
        }
        if !verifying && voicedSamples >= minVerifyVoicedSamples {
            startVerifyLocked(data: pending, mode: .unlock)
        }
        lock.unlock()
        return nil
    }

    private enum VerifyMode { case unlock, watch }

    /// Must be called with `lock` held.
    private func startVerifyLocked(data: Data, mode: VerifyMode) {
        verifying = true
        token += 1
        let myToken = token
        let audio = analysisAudio(data)
        let tpl = template
        let thr = threshold
        let eng = engine

        if mode == .unlock {
            DispatchQueue.main.async { [weak self] in self?.onVerifying?() }
        }
        verifyQueue.async { [weak self] in
            let embedding = eng.embedding(pcm16: audio)
            let cos = embedding.map { voiceprintCosine($0, tpl) } ?? -1
            guard let self = self else { return }
            self.lock.lock()
            guard self.enabled && self.token == myToken else {
                self.lock.unlock()
                return
            }
            self.verifying = false
            if cos >= thr {
                if mode == .unlock {
                    self.verified = true
                    self.outbox.append(self.pending)
                    self.pending.removeAll(keepingCapacity: true)
                    self.voicedSamples = 0
                    self.silenceSamples = 0
                    self.isSpeaking = false
                    self.watch.removeAll(keepingCapacity: true)
                    self.watchNewSamples = 0
                    self.nextWatchVerifyAt = ProcessInfo.processInfo.systemUptime + 0.5
                    self.token += 1
                    self.lock.unlock()
                    AppLog.log(String(format: "voiceprint verified cos=%.3f", cos))
                    DispatchQueue.main.async { self.onVerified?() }
                } else {
                    self.watchNewSamples = 0
                    self.nextWatchVerifyAt = ProcessInfo.processInfo.systemUptime + 0.35
                    self.token += 1
                    self.lock.unlock()
                }
            } else {
                let now = ProcessInfo.processInfo.systemUptime
                var shouldNotify = false
                if now - self.lastRejectNotify > 1.5 {
                    self.lastRejectNotify = now
                    shouldNotify = true
                }
                if mode == .unlock {
                    self.pending.removeAll(keepingCapacity: true)
                    self.voicedSamples = 0
                    self.silenceSamples = 0
                    self.token += 1
                    self.lock.unlock()
                } else {
                    self.verified = false
                    self.pending.removeAll(keepingCapacity: true)
                    self.outbox.removeAll(keepingCapacity: true)
                    self.watch.removeAll(keepingCapacity: true)
                    self.voicedSamples = 0
                    self.silenceSamples = 0
                    self.watchNewSamples = 0
                    self.isSpeaking = false
                    self.token += 1
                    self.lock.unlock()
                }
                AppLog.log(String(format: "voiceprint rejected cos=%.3f", cos))
                if shouldNotify {
                    DispatchQueue.main.async { self.onRejected?(cos) }
                }
            }
        }
    }
}
