// DoubaoCall — native macOS app for the Doubao SeedRealtime screen-control demo.
// Build: ./build_app.sh  (swiftc tools/app.swift + bundled server.py/skyctl)
//
// The app is a menu-bar (LSUIElement) application:
// - Typing an API key opens in a native Keychain-backed dialog (no web page).
// - Starting a call captures the screen (2 FPS) + microphone natively and talks
//   to the local Python engine, which proxies the Doubao realtime WebSocket.
// - A pretty floating Doubao orb appears ONLY while a call is active.
//   Clicking the orb hangs up (hover turns it into a red hang-up button).
// - Optional local voiceprint lock (CoreML ECAPA-TDNN) gates the microphone so
//   only the enrolled owner's speech is forwarded to Doubao.

import AppKit
import AVFoundation
@preconcurrency import ScreenCaptureKit
import Security
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Darwin

// MARK: - Logging

enum AppLog {
    private static let queue = DispatchQueue(label: "doubao.applog")
    static let fileURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("DoubaoCall.log")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        return url
    }()

    static func log(_ message: String) {
        let stamp: String = {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
            return f.string(from: Date())
        }()
        let line = "[\(stamp)] \(message)\n"
        queue.async {
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                handle.seekToEndOfFile()
                handle.write(line.data(using: .utf8) ?? Data())
                try? handle.close()
            }
        }
    }

    static func open() {
        NSWorkspace.shared.open(fileURL)
    }
}

// MARK: - Keychain

enum Keychain {
    private static let service = "com.local.doubaocall"
    private static let account = "volc_api_key"
    private static let voiceprintAccount = "voiceprint_embedding"

    private static func loadData(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    private static func saveData(_ data: Data, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        SecItemAdd(add as CFDictionary, nil)
    }

    static func load() -> String {
        guard let data = loadData(account: account),
              let value = String(data: data, encoding: .utf8) else { return "" }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func save(_ value: String) {
        saveData(value.data(using: .utf8) ?? Data(), account: account)
    }

    static func loadVoiceprint() -> [Float]? {
        guard let data = loadData(account: voiceprintAccount),
              data.count == VoiceprintEngine.embeddingDim * MemoryLayout<Float>.size else { return nil }
        var vector = [Float](repeating: 0, count: VoiceprintEngine.embeddingDim)
        data.withUnsafeBytes { buf in
            for i in 0..<VoiceprintEngine.embeddingDim {
                vector[i] = buf.loadUnaligned(fromByteOffset: i * 4, as: Float.self)
            }
        }
        var sumSq: Float = 0
        for v in vector { sumSq += v * v }
        let norm = sqrtf(sumSq)
        guard norm.isFinite, norm > 0.1 else { return nil }
        return vector
    }

    static func saveVoiceprint(_ vector: [Float]) {
        guard vector.count == VoiceprintEngine.embeddingDim else { return }
        let data = vector.withUnsafeBufferPointer { Data(buffer: $0) }
        saveData(data, account: voiceprintAccount)
    }
}

// MARK: - HTTP

struct ApiFailure: Error {
    let message: String
    let payload: [String: Any]
}

func apiCall(base: String,
             path: String,
             method: String = "GET",
             body: [String: Any]? = nil,
             timeout: TimeInterval = 30,
             completion: @escaping (Result<[String: Any], ApiFailure>) -> Void) {
    guard let url = URL(string: base + path) else {
        completion(.failure(ApiFailure(message: "无效的本地服务地址", payload: [:])))
        return
    }
    var req = URLRequest(url: url, timeoutInterval: timeout)
    req.httpMethod = method
    req.cachePolicy = .reloadIgnoringLocalCacheData
    if let body = body {
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        } catch {
            completion(.failure(ApiFailure(message: "请求编码失败：\(error.localizedDescription)", payload: [:])))
            return
        }
    }
    URLSession.shared.dataTask(with: req) { data, response, error in
        if let error = error {
            completion(.failure(ApiFailure(message: error.localizedDescription, payload: [:])))
            return
        }
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        var obj: [String: Any] = [:]
        if let data = data,
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            obj = parsed
        }
        let okFlag = (obj["ok"] as? Bool) ?? true
        if statusCode >= 200 && statusCode < 300 && okFlag {
            completion(.success(obj))
        } else {
            let message = (obj["error"] as? String)
                ?? (obj["message"] as? String)
                ?? "本地服务返回 HTTP \(statusCode)"
            completion(.failure(ApiFailure(message: message, payload: obj)))
        }
    }.resume()
}

// MARK: - Backend process

final class Backend {
    private(set) var port = 8790
    private(set) var ready = false
    private var process: Process?
    private var pipe: Pipe?
    var baseURL: String { "http://127.0.0.1:\(port)" }

    private func findPython() -> String? {
        var candidates: [String] = []
        if let custom = ProcessInfo.processInfo.environment["DOUBAO_PYTHON"], !custom.isEmpty {
            candidates.append(custom)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3",
        ])
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    private func findFreePort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return 8790 }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return 8790 }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        guard named == 0 else { return 8790 }
        let p = Int(UInt16(bigEndian: actual.sin_port))
        return p > 0 ? p : 8790
    }

    private func readDotEnv() -> [String: String] {
        var result: [String: String] = [:]
        var candidates: [URL] = []
        if let resource = Bundle.main.resourceURL {
            candidates.append(resource.appendingPathComponent(".env"))
        }
        // dist/DoubaoCall.app -> project root is two levels up.
        candidates.append(Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".env"))
        for url in candidates {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for rawLine in text.split(separator: "\n") {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty || line.hasPrefix("#") { continue }
                guard let eq = line.firstIndex(of: "=") else { continue }
                let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
                var value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
                    value = String(value.dropFirst().dropLast())
                } else if value.hasPrefix("'") && value.hasSuffix("'") && value.count >= 2 {
                    value = String(value.dropFirst().dropLast())
                }
                if !key.isEmpty && !value.isEmpty { result[key] = value }
            }
        }
        return result
    }

    func start(completion: @escaping (Bool) -> Void) {
        guard let resourceURL = Bundle.main.resourceURL else {
            DispatchQueue.main.async { completion(false) }
            return
        }
        let serverPath = resourceURL.appendingPathComponent("server.py").path
        guard FileManager.default.fileExists(atPath: serverPath) else {
            AppLog.log("server.py missing in app bundle at \(serverPath)")
            DispatchQueue.main.async { completion(false) }
            return
        }
        guard let python = findPython() else {
            AppLog.log("python3 not found")
            DispatchQueue.main.async { completion(false) }
            return
        }
        port = findFreePort()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: python)
        proc.arguments = [serverPath, "--port", "\(port)"]
        proc.currentDirectoryURL = resourceURL
        var env = ProcessInfo.processInfo.environment
        for (key, value) in readDotEnv() where env[key] == nil {
            env[key] = value
        }
        env["PYTHONUNBUFFERED"] = "1"
        proc.environment = env
        let output = Pipe()
        proc.standardOutput = output
        proc.standardError = output
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                AppLog.log("backend: \(text.trimmingCharacters(in: .newlines))")
            }
        }
        do {
            try proc.run()
        } catch {
            AppLog.log("failed to launch backend: \(error)")
            DispatchQueue.main.async { completion(false) }
            return
        }
        process = proc
        pipe = output
        AppLog.log("backend spawned pid=\(proc.processIdentifier) python=\(python) port=\(port)")
        waitReady(deadline: Date().addingTimeInterval(15), completion: completion)
    }

    private func waitReady(deadline: Date, completion: @escaping (Bool) -> Void) {
        if let proc = process, !proc.isRunning {
            AppLog.log("backend exited before ready")
            DispatchQueue.main.async { completion(false) }
            return
        }
        if Date() >= deadline {
            AppLog.log("backend startup timeout")
            DispatchQueue.main.async { completion(false) }
            return
        }
        apiCall(base: baseURL, path: "/api/config", timeout: 1) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                self.ready = true
                AppLog.log("backend ready on port \(self.port)")
                DispatchQueue.main.async { completion(true) }
            case .failure:
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    self.waitReady(deadline: deadline, completion: completion)
                }
            }
        }
    }

    func stop() {
        ready = false
        pipe?.fileHandleForReading.readabilityHandler = nil
        if let proc = process, proc.isRunning {
            proc.terminate()
        }
        process = nil
    }
}

// MARK: - Audio playback

final class PcmPlayer {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format: AVAudioFormat
    private var scheduledEnd: TimeInterval = 0

    /// True while any scheduled assistant audio is still audible (with a small tail margin).
    var isAudiblyPlaying: Bool {
        ProcessInfo.processInfo.systemUptime < scheduledEnd + 0.18
    }

    init() {
        format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                               sampleRate: 24000,
                               channels: 1,
                               interleaved: false)!
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.prepare()
    }

    private func ensureRunning() {
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                AppLog.log("playback engine start failed: \(error)")
            }
        }
        if !player.isPlaying {
            player.play()
        }
    }

    func play(base64: String) {
        guard let data = Data(base64Encoded: base64), data.count >= 2 else { return }
        let count = data.count / 2
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        guard let channel = buffer.floatChannelData?[0] else { return }
        data.withUnsafeBytes { raw in
            for i in 0..<count {
                let sample = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                channel[i] = Float(Int16(littleEndian: sample)) / 32768.0
            }
        }
        ensureRunning()
        let now = ProcessInfo.processInfo.systemUptime
        let start = max(now, scheduledEnd)
        scheduledEnd = start + Double(count) / 24000.0
        player.scheduleBuffer(buffer, completionHandler: nil)
    }

    func stop() {
        player.stop()
        scheduledEnd = 0
    }
}

func makeMonoFloatBuffer(from buffer: AVAudioPCMBuffer, format: AVAudioFormat) -> AVAudioPCMBuffer? {
    guard let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength),
          let src = buffer.floatChannelData,
          let dst = mono.floatChannelData?[0] else { return nil }
    mono.frameLength = buffer.frameLength
    let frames = Int(buffer.frameLength)
    let channels = max(1, Int(buffer.format.channelCount))
    if channels == 1 {
        memcpy(dst, src[0], frames * MemoryLayout<Float>.size)
    } else {
        let inv = 1.0 / Float(channels)
        for i in 0..<frames {
            var sum: Float = 0
            for c in 0..<channels { sum += src[c][i] }
            dst[i] = sum * inv
        }
    }
    return mono
}

// MARK: - Media capture (mic + screen)

final class MediaController {
    // --- microphone ---
    private var audioEngine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var tapInstalled = false
    private let pcmLock = NSLock()
    private var pcmBuffer = Data()
    private var _muted = false
    private var _assistantSuppressed = false
    var isMuted: Bool {
        get {
            pcmLock.lock()
            defer { pcmLock.unlock() }
            return _muted
        }
        set {
            pcmLock.lock()
            _muted = newValue
            if newValue { pcmBuffer.removeAll(keepingCapacity: true) }
            pcmLock.unlock()
        }
    }
    var isAssistantSuppressed: Bool {
        get {
            pcmLock.lock()
            defer { pcmLock.unlock() }
            return _assistantSuppressed
        }
        set {
            pcmLock.lock()
            _assistantSuppressed = newValue
            // Drop anything captured while Doubao was talking (speaker echo) or during transitions.
            pcmBuffer.removeAll(keepingCapacity: true)
            pcmLock.unlock()
        }
    }

    // --- audio sending ---
    private let sendQueue = DispatchQueue(label: "doubao.audio.send", qos: .userInteractive)
    private var sendTimer: DispatchSourceTimer?
    private let sendStateLock = NSLock()
    private var audioInFlight = false
    private var sendSessionId: String?
    private var sendBaseURL = ""
    private var onSessionLost: (() -> Void)?

    // --- voiceprint lock ---
    private var voiceprintGate: VoiceprintGate?
    var onVoiceprintVerifying: (() -> Void)?
    var onVoiceprintVerified: (() -> Void)?
    var onVoiceprintRejected: ((Float) -> Void)?

    func configureVoiceprint(engine: VoiceprintEngine?, template: [Float]?, threshold: Float) {
        voiceprintGate?.disable()
        if let engine = engine, let template = template, template.count == VoiceprintEngine.embeddingDim {
            let gate = VoiceprintGate(engine: engine, template: template, threshold: threshold)
            gate.onVerifying = { [weak self] in self?.onVoiceprintVerifying?() }
            gate.onVerified = { [weak self] in self?.onVoiceprintVerified?() }
            gate.onRejected = { [weak self] cos in self?.onVoiceprintRejected?(cos) }
            voiceprintGate = gate
        } else {
            voiceprintGate = nil
        }
    }

    // --- screen capture ---
    private var screenFilter: SCContentFilter?
    private var screenConfig: SCStreamConfiguration?
    private var frameTimer: Timer?
    private var frameInFlight = false
    private var frameSeq = 0
    private var frameSessionId: String?
    private var frameBaseURL = ""

    // MARK: microphone

    func startMic() throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        do {
            if !input.isVoiceProcessingEnabled {
                try input.setVoiceProcessingEnabled(true)
            }
        } catch {
            AppLog.log("voice processing/AEC unavailable: \(error.localizedDescription)")
        }
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(domain: "DoubaoCall", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "没有可用的麦克风输入设备"])
        }
        guard let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                               sampleRate: 16000,
                                               channels: 1,
                                               interleaved: true),
              let monoInputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                  sampleRate: inputFormat.sampleRate,
                                                  channels: 1,
                                                  interleaved: false),
              let conv = AVAudioConverter(from: monoInputFormat, to: outputFormat) else {
            throw NSError(domain: "DoubaoCall", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "无法初始化麦克风音频转换器"])
        }
        AppLog.log("mic started: VP=\(input.isVoiceProcessingEnabled) channels=\(inputFormat.channelCount) rate=\(inputFormat.sampleRate)")
        input.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            guard let self = self, !self.isMuted else { return }
            guard let mono = makeMonoFloatBuffer(from: buffer, format: monoInputFormat) else { return }
            let ratio = outputFormat.sampleRate / monoInputFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(mono.frameLength) * ratio) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
            var error: NSError?
            var provided = false
            let status = conv.convert(to: out, error: &error) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return mono
            }
            if status == .error { return }
            guard out.frameLength > 0, let ptr = out.int16ChannelData?[0] else { return }
            let data = Data(bytes: ptr, count: Int(out.frameLength) * MemoryLayout<Int16>.size)
            self.appendPcm(data)
        }
        engine.prepare()
        try engine.start()
        audioEngine = engine
        converter = conv
        tapInstalled = true
        pcmLock.lock()
        pcmBuffer.removeAll(keepingCapacity: true)
        pcmLock.unlock()
    }

    private func appendPcm(_ data: Data) {
        pcmLock.lock()
        if pcmBuffer.count < 96000 {
            pcmBuffer.append(data)
            if pcmBuffer.count > 96000 {
                pcmBuffer.removeFirst(pcmBuffer.count - 96000)
            }
        }
        pcmLock.unlock()
    }

    private func takeInputFrame() -> (data: Data, muted: Bool) {
        let frameSize = 640 // 20 ms @ 16 kHz mono Int16
        pcmLock.lock()
        if _muted {
            pcmLock.unlock()
            return (Data(count: frameSize), true)
        }
        if pcmBuffer.count >= frameSize {
            let frame = pcmBuffer.prefix(frameSize)
            pcmBuffer.removeFirst(frameSize)
            pcmLock.unlock()
            return (Data(frame), false)
        }
        pcmLock.unlock()
        return (Data(count: frameSize), false)
    }

    func startAudioSending(sessionId: String, baseURL: String, onSessionLost: @escaping () -> Void) {
        stopSendingAudio()
        sendStateLock.lock()
        self.sendSessionId = sessionId
        self.sendBaseURL = baseURL
        self.onSessionLost = onSessionLost
        self.audioInFlight = false
        sendStateLock.unlock()
        let timer = DispatchSource.makeTimerSource(queue: sendQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.sendAudioTick() }
        timer.resume()
        sendTimer = timer
    }

    private func sendAudioTick() {
        sendStateLock.lock()
        if audioInFlight || sendSessionId == nil {
            sendStateLock.unlock()
            return
        }
        audioInFlight = true
        let sid = sendSessionId!
        let base = sendBaseURL
        sendStateLock.unlock()

        var outgoing: Data?
        if isAssistantSuppressed {
            // Half-duplex guard: while Doubao is speaking, never feed speaker output/echo back.
            voiceprintGate?.notifySilence()
            outgoing = Data(count: 640)
        } else {
            let (rawFrame, muted) = takeInputFrame()
            if muted {
                voiceprintGate?.notifySilence()
                outgoing = rawFrame
            } else if let gate = voiceprintGate {
                outgoing = gate.process(frame: rawFrame)
            } else {
                outgoing = rawFrame
            }
        }
        let audioData: Data
        if let out = outgoing, !out.isEmpty {
            audioData = out
        } else {
            // While the gate holds/drops audio, keep the upstream audio stream alive
            // with silence so server VAD still sees a continuous 20 ms timeline.
            audioData = Data(count: 640)
        }
        let payload: [String: Any] = ["session_id": sid, "audio": audioData.base64EncodedString()]
        apiCall(base: base, path: "/api/audio", method: "POST", body: payload, timeout: 5) { [weak self] result in
            guard let self = self else { return }
            self.sendStateLock.lock()
            let currentSid = self.sendSessionId
            let lostCallback = self.onSessionLost
            self.audioInFlight = false
            self.sendStateLock.unlock()
            guard currentSid == sid else { return }
            if case .failure(let failure) = result {
                if failure.message.contains("session not found") || failure.message.contains("会话已结束") {
                    DispatchQueue.main.async { lostCallback?() }
                }
            }
        }
    }

    func stopSendingAudio() {
        sendTimer?.cancel()
        sendTimer = nil
        sendStateLock.lock()
        sendSessionId = nil
        onSessionLost = nil
        audioInFlight = false
        sendStateLock.unlock()
    }

    func stopMic() {
        if let engine = audioEngine {
            if tapInstalled {
                engine.inputNode.removeTap(onBus: 0)
                tapInstalled = false
            }
            engine.stop()
        }
        audioEngine = nil
        converter = nil
        pcmLock.lock()
        pcmBuffer.removeAll(keepingCapacity: true)
        pcmLock.unlock()
    }

    // MARK: screen

    func prepareScreen(completion: @escaping (Result<Void, ApiFailure>) -> Void) {
        if !CGPreflightScreenCaptureAccess() {
            let granted = CGRequestScreenCaptureAccess()
            if !granted {
                DispatchQueue.main.async {
                    completion(.failure(ApiFailure(
                        message: "未获得屏幕录制权限。请到「系统设置 → 隐私与安全性 → 屏幕录制」中勾选 DoubaoCall（或启动它的终端），授权后重新打开 App 再试。",
                        payload: [:])))
                }
                return
            }
        }
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                    ?? content.displays.first else {
                    throw NSError(domain: "DoubaoCall", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: "没有找到可共享的显示器"])
                }
                let myPID = ProcessInfo.processInfo.processIdentifier
                let ownWindows = content.windows.filter { $0.owningApplication?.processID == myPID }
                let filter = SCContentFilter(display: display, excludingWindows: ownWindows)
                let w = CGFloat(display.width)
                let h = CGFloat(display.height)
                guard w > 0, h > 0 else {
                    throw NSError(domain: "DoubaoCall", code: 4,
                                  userInfo: [NSLocalizedDescriptionKey: "显示器尺寸异常"])
                }
                let scale = min(1280.0 / max(w, h), 720.0 / min(w, h))
                let cfg = SCStreamConfiguration()
                cfg.width = max(2, Int((w * scale).rounded()))
                cfg.height = max(2, Int((h * scale).rounded()))
                cfg.showsCursor = true
                cfg.captureResolution = .best
                // One test frame to make sure capture really works before starting the call.
                _ = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                DispatchQueue.main.async {
                    self.screenFilter = filter
                    self.screenConfig = cfg
                    completion(.success(()))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(ApiFailure(
                        message: "屏幕采集初始化失败：\(error.localizedDescription)\n请确认已在「系统设置 → 隐私与安全性 → 屏幕录制」中允许 DoubaoCall，然后重新打开 App。",
                        payload: [:])))
                }
            }
        }
    }

    func startFrameLoop(sessionId: String, baseURL: String) {
        stopFrameLoop(resetScreen: false)
        frameSessionId = sessionId
        frameBaseURL = baseURL
        frameInFlight = false
        frameSeq = 0
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.captureAndSendFrame()
        }
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
        captureAndSendFrame()
    }

    private func encodeJPEG(_ image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private func captureAndSendFrame() {
        guard !frameInFlight,
              let filter = screenFilter,
              let cfg = screenConfig,
              let sid = frameSessionId else { return }
        frameInFlight = true
        frameSeq += 1
        let seq = frameSeq
        let base = frameBaseURL
        Task {
            defer { DispatchQueue.main.async { self.frameInFlight = false } }
            do {
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                var quality: CGFloat = 0.82
                var data = self.encodeJPEG(image, quality: quality)
                var guardCount = 0
                while let d = data, d.base64EncodedString().count > 142000, quality > 0.45, guardCount < 4 {
                    quality -= 0.12
                    guardCount += 1
                    data = self.encodeJPEG(image, quality: quality)
                }
                guard let jpeg = data, self.frameSessionId == sid else { return }
                let imageB64 = jpeg.base64EncodedString()
                let payload: [String: Any] = [
                    "session_id": sid,
                    "image": imageB64,
                    "frame_id": "frame_\(seq)",
                ]
                apiCall(base: base, path: "/api/image", method: "POST", body: payload, timeout: 8) { _ in }
            } catch {
                AppLog.log("screen capture failed: \(error.localizedDescription)")
            }
        }
    }

    func stopFrameLoop(resetScreen: Bool = true) {
        frameTimer?.invalidate()
        frameTimer = nil
        frameSessionId = nil
        frameInFlight = false
        if resetScreen {
            screenFilter = nil
            screenConfig = nil
        }
    }

    func stopAll() {
        stopSendingAudio()
        stopFrameLoop()
        stopMic()
        voiceprintGate?.disable()
        voiceprintGate = nil
        isAssistantSuppressed = false
    }
}

// MARK: - SSE event stream

final class EventStream: NSObject, URLSessionDataDelegate {
    var onEvent: (([String: Any]) -> Void)?
    var onDisconnect: ((Error?) -> Void)?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var buffer = Data()
    private var stopped = false

    func start(url: URL) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3600
        config.timeoutIntervalForResource = 0
        let s = URLSession(configuration: config, delegate: self, delegateQueue: OperationQueue.main)
        session = s
        let t = s.dataTask(with: url)
        task = t
        t.resume()
    }

    func stop() {
        stopped = true
        task?.cancel()
        session?.invalidateAndCancel()
        task = nil
        session = nil
        buffer.removeAll()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if stopped { return }
        buffer.append(data)
        let separator = Data("\n\n".utf8)
        while let range = buffer.range(of: separator) {
            let chunk = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
            buffer.removeSubrange(buffer.startIndex..<range.upperBound)
            guard let text = String(data: chunk, encoding: .utf8) else { continue }
            for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.hasPrefix("data:") {
                    let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if let d = json.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                        onEvent?(obj)
                    }
                }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if stopped { return }
        if let error = error {
            DispatchQueue.main.async { [weak self] in self?.onDisconnect?(error) }
        }
    }
}

// MARK: - HUD state & views

struct HudDisplay {
    var active = true
    var status = "正在接通…"
    var kind = "busy"
    var speaker = ""
    var text = ""
    var action = ""
    var timerText = ""
}

func hudKindColor(_ kind: String) -> NSColor {
    switch kind {
    case "listening": return NSColor(calibratedRed: 0.18, green: 0.85, blue: 0.42, alpha: 1)
    case "speaking": return NSColor(calibratedRed: 0.30, green: 0.62, blue: 1.0, alpha: 1)
    case "thinking": return NSColor(calibratedRed: 1.0, green: 0.64, blue: 0.12, alpha: 1)
    case "busy": return NSColor(calibratedWhite: 0.72, alpha: 1)
    default: return NSColor(calibratedRed: 0.42, green: 0.62, blue: 1.0, alpha: 1)
    }
}

final class OrbView: NSView {
    var state = HudDisplay()
    var onHangup: (() -> Void)?
    private var hovered = false {
        didSet { needsDisplay = true }
    }
    private var timer: Timer?
    private var phase: CGFloat = 0

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self,
                                       userInfo: nil))
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        toolTip = "点击挂断"
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) { onHangup?() }
    }

    func startAnimation() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.phase += CGFloat(1.0 / 30.0 / 1.8)
            if self.phase > 1000 { self.phase = 0 }
            self.needsDisplay = true
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stopAnimation() {
        timer?.invalidate()
        timer = nil
        hovered = false
    }

    private func roundedFont(size: CGFloat) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: .bold)
        if let descriptor = base.fontDescriptor.withDesign(.rounded),
           let font = NSFont(descriptor: descriptor, size: size) {
            return font
        }
        return base
    }

    private func symbolImage(_ name: String, pointSize: CGFloat, color: NSColor) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let sizeCfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        let colorCfg = NSImage.SymbolConfiguration(paletteColors: [color])
        return base.withSymbolConfiguration(sizeCfg.applying(colorCfg))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        let orbSize: CGFloat = 64
        let cx = bounds.width / 2
        let cy: CGFloat = 34
        let orbRect = NSRect(x: cx - orbSize / 2, y: cy - orbSize / 2, width: orbSize, height: orbSize)
        let kindColor = hudKindColor(state.kind)

        // Breathing pulse rings around the orb while a call is active.
        if state.active && !hovered {
            for i in 0..<2 {
                let t = (phase + CGFloat(i) * 0.5).truncatingRemainder(dividingBy: 1.0)
                let radius = orbSize / 2 + 2 + t * 13
                let ringRect = NSRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2)
                let ring = NSBezierPath(ovalIn: ringRect)
                kindColor.withAlphaComponent((1 - t) * 0.38).setStroke()
                ring.lineWidth = 2.2
                ring.stroke()
            }
        }

        // Soft colored glow/shadow.
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = hovered ? 18 : 15
        shadow.shadowOffset = NSSize(width: 0, height: -4)
        shadow.shadowColor = (hovered
            ? NSColor(calibratedRed: 1.0, green: 0.24, blue: 0.34, alpha: 0.7)
            : kindColor.withAlphaComponent(0.62))
        shadow.set()
        let orbPath = NSBezierPath(ovalIn: orbRect)
        if hovered {
            NSColor(calibratedRed: 0.96, green: 0.22, blue: 0.33, alpha: 1).setFill()
        } else {
            NSColor(calibratedRed: 0.30, green: 0.46, blue: 1.0, alpha: 1).setFill()
        }
        orbPath.fill()
        NSGraphicsContext.restoreGraphicsState()

        // Rich aurora gradient.
        let colors: [NSColor] = hovered ? [
            NSColor(calibratedRed: 1.0, green: 0.62, blue: 0.52, alpha: 1),
            NSColor(calibratedRed: 0.98, green: 0.24, blue: 0.36, alpha: 1),
            NSColor(calibratedRed: 0.72, green: 0.07, blue: 0.24, alpha: 1),
        ] : [
            NSColor(calibratedRed: 0.44, green: 0.93, blue: 1.0, alpha: 1),
            NSColor(calibratedRed: 0.28, green: 0.54, blue: 1.0, alpha: 1),
            NSColor(calibratedRed: 0.47, green: 0.29, blue: 0.96, alpha: 1),
            NSColor(calibratedRed: 0.87, green: 0.27, blue: 0.86, alpha: 1),
        ]
        NSGradient(colors: colors)?.draw(in: orbPath, angle: -55)

        // Glossy highlight.
        NSGraphicsContext.saveGraphicsState()
        orbPath.addClip()
        let glossRect = NSRect(x: orbRect.minX + 6, y: orbRect.minY + 3,
                               width: orbRect.width - 12, height: orbRect.height * 0.52)
        if let gloss = NSGradient(starting: NSColor(calibratedWhite: 1, alpha: 0.42),
                                  ending: NSColor(calibratedWhite: 1, alpha: 0.0)) {
            gloss.draw(in: NSBezierPath(ovalIn: glossRect), angle: 90)
        }
        NSGraphicsContext.restoreGraphicsState()

        // Inner rim.
        let rim = NSBezierPath(ovalIn: orbRect.insetBy(dx: 0.8, dy: 0.8))
        NSColor(calibratedWhite: 1, alpha: 0.34).setStroke()
        rim.lineWidth = 1.1
        rim.stroke()

        if hovered {
            if let icon = symbolImage("phone.down.fill", pointSize: 25, color: .white) {
                let size = icon.size
                let rect = NSRect(x: orbRect.midX - size.width / 2,
                                  y: orbRect.midY - size.height / 2,
                                  width: size.width,
                                  height: size.height)
                icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            } else {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: roundedFont(size: 20), .foregroundColor: NSColor.white,
                ]
                let glyph = "断" as NSString
                let gs = glyph.size(withAttributes: attrs)
                glyph.draw(at: NSPoint(x: orbRect.midX - gs.width / 2,
                                       y: orbRect.midY - gs.height / 2 - 1),
                           withAttributes: attrs)
            }
        } else {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: roundedFont(size: 26), .foregroundColor: NSColor.white,
            ]
            let glyph = "豆" as NSString
            let gs = glyph.size(withAttributes: attrs)
            glyph.draw(at: NSPoint(x: orbRect.midX - gs.width / 2,
                                   y: orbRect.midY - gs.height / 2 - 1),
                       withAttributes: attrs)
        }

        // Small live state dot on the bottom-right edge.
        if state.active && !hovered {
            let d: CGFloat = 11
            let dotRect = NSRect(x: orbRect.maxX - d - 2, y: orbRect.maxY - d - 2, width: d, height: d)
            NSColor.white.setFill()
            NSBezierPath(ovalIn: dotRect.insetBy(dx: -2, dy: -2)).fill()
            kindColor.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
        }

        // Hover hint pill.
        if hovered {
            let label = "点击挂断" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: NSColor(calibratedWhite: 1, alpha: 0.96),
            ]
            let size = label.size(withAttributes: attrs)
            let w = ceil(size.width) + 22
            let h: CGFloat = 21
            let rect = NSRect(x: (bounds.width - w) / 2, y: 73, width: w, height: h)
            let path = NSBezierPath(roundedRect: rect, xRadius: h / 2, yRadius: h / 2)
            NSColor(calibratedRed: 0.48, green: 0.05, blue: 0.15, alpha: 0.92).setFill()
            path.fill()
            NSColor(calibratedRed: 1.0, green: 0.55, blue: 0.62, alpha: 0.28).setStroke()
            path.lineWidth = 0.8
            path.stroke()
            label.draw(at: NSPoint(x: rect.minX + 11,
                                   y: rect.midY - size.height / 2 - 0.5),
                       withAttributes: attrs)
        }
    }
}

final class BubbleView: NSView {
    var state = HudDisplay()
    private let bubbleFont = NSFont.systemFont(ofSize: 15.5, weight: .semibold)
    private let pillFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private let actionFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    private let bubbleMaxTextWidth: CGFloat = 430

    override var isFlipped: Bool { true }

    private func clippedText(_ text: String, _ limit: Int) -> String {
        if text.count <= limit { return text }
        return String(text.prefix(limit)) + "…"
    }

    private func bubbleMetrics() -> (text: String, textWidth: CGFloat, width: CGFloat, height: CGFloat) {
        let t = clippedText(state.text.trimmingCharacters(in: .whitespacesAndNewlines), 170)
        let attrs: [NSAttributedString.Key: Any] = [.font: bubbleFont]
        let bounding = (t as NSString).boundingRect(
            with: NSSize(width: bubbleMaxTextWidth, height: 400),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs)
        let tw = min(bubbleMaxTextWidth, ceil(bounding.width))
        let th = ceil(bounding.height)
        return (t, tw, tw + 36, th + 22)
    }

    func preferredHeight() -> CGFloat {
        let txt = state.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !txt.isEmpty {
            let m = bubbleMetrics()
            return 30 + 10 + m.height + 6
        }
        if !state.action.isEmpty {
            return 30 + 8 + 24 + 8
        }
        return 30 + 2
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        // ---- status pill ----
        var statusTextValue = state.status.isEmpty ? "聆听中…" : state.status
        if state.active && !state.timerText.isEmpty {
            statusTextValue += " · \(state.timerText)"
        }
        let statusText = statusTextValue as NSString
        let statusAttrs: [NSAttributedString.Key: Any] = [
            .font: pillFont,
            .foregroundColor: NSColor(calibratedWhite: 1.0, alpha: 0.96),
        ]
        let stSize = statusText.size(withAttributes: statusAttrs)
        let dotD: CGFloat = 8
        let pillH: CGFloat = 30
        let pillW = ceil(stSize.width) + dotD + 40
        let pillRect = NSRect(x: (bounds.width - pillW) / 2, y: 0, width: pillW, height: pillH)
        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: pillH / 2, yRadius: pillH / 2)
        NSGraphicsContext.saveGraphicsState()
        let pShadow = NSShadow()
        pShadow.shadowBlurRadius = 12
        pShadow.shadowOffset = NSSize(width: 0, height: -3)
        pShadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.30)
        pShadow.set()
        NSColor(calibratedWhite: 0.055, alpha: 0.84).setFill()
        pillPath.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor(calibratedWhite: 1.0, alpha: 0.15).setStroke()
        pillPath.lineWidth = 0.9
        pillPath.stroke()

        let textX = pillRect.minX + 16
        statusText.draw(at: NSPoint(x: textX, y: pillRect.midY - stSize.height / 2 - 0.5),
                        withAttributes: statusAttrs)
        let dotRect = NSRect(x: textX + stSize.width + 9,
                             y: pillRect.midY - dotD / 2,
                             width: dotD, height: dotD)
        hudKindColor(state.kind).setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        // ---- subtitle bubble ----
        let txt = state.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !txt.isEmpty {
            let m = bubbleMetrics()
            let bx = (bounds.width - m.width) / 2
            let by: CGFloat = 40
            let bubbleRect = NSRect(x: bx, y: by, width: m.width, height: m.height)
            let bubblePath = NSBezierPath(roundedRect: bubbleRect, xRadius: 18, yRadius: 18)
            NSGraphicsContext.saveGraphicsState()
            let bShadow = NSShadow()
            bShadow.shadowBlurRadius = 16
            bShadow.shadowOffset = NSSize(width: 0, height: -4)
            bShadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.34)
            bShadow.set()
            if state.speaker == "user" {
                NSColor(calibratedRed: 0.10, green: 0.27, blue: 0.66, alpha: 0.92).setFill()
            } else {
                NSColor(calibratedRed: 0.055, green: 0.06, blue: 0.075, alpha: 0.88).setFill()
            }
            bubblePath.fill()
            NSGraphicsContext.restoreGraphicsState()
            NSColor(calibratedWhite: 1.0, alpha: 0.12).setStroke()
            bubblePath.lineWidth = 0.9
            bubblePath.stroke()

            let textColor: NSColor = state.speaker == "user"
                ? NSColor(calibratedRed: 0.88, green: 0.94, blue: 1.0, alpha: 1)
                : NSColor(calibratedWhite: 1.0, alpha: 0.97)
            let attrs: [NSAttributedString.Key: Any] = [.font: bubbleFont, .foregroundColor: textColor]
            (m.text as NSString).draw(
                with: NSRect(x: bubbleRect.minX + 18,
                             y: bubbleRect.minY + 11,
                             width: m.textWidth + 2,
                             height: m.height - 14),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs)
        } else if !state.action.isEmpty {
            let label = clippedText(state.action, 44) as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: actionFont,
                .foregroundColor: NSColor(calibratedWhite: 1.0, alpha: 0.90),
            ]
            let asize = label.size(withAttributes: attrs)
            let w = ceil(asize.width) + 28
            let h: CGFloat = 24
            let r = NSRect(x: (bounds.width - w) / 2, y: 38, width: w, height: h)
            let p = NSBezierPath(roundedRect: r, xRadius: h / 2, yRadius: h / 2)
            NSGraphicsContext.saveGraphicsState()
            let aShadow = NSShadow()
            aShadow.shadowBlurRadius = 9
            aShadow.shadowOffset = NSSize(width: 0, height: -2)
            aShadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.28)
            aShadow.set()
            NSColor(calibratedWhite: 0.055, alpha: 0.68).setFill()
            p.fill()
            NSGraphicsContext.restoreGraphicsState()
            NSColor(calibratedWhite: 1.0, alpha: 0.10).setStroke()
            p.lineWidth = 0.8
            p.stroke()
            label.draw(at: NSPoint(x: r.minX + 14, y: r.midY - asize.height / 2 - 0.5),
                       withAttributes: attrs)
        }
    }
}

final class FloatingHUD {
    private let orbView = OrbView()
    private let bubbleView = BubbleView()
    private var orbPanel: NSPanel?
    private var bubblePanel: NSPanel?
    var state = HudDisplay()
    private var visible = false
    var onHangup: (() -> Void)? {
        didSet { orbView.onHangup = onHangup }
    }

    private func makePanel(interactive: Bool, size: NSSize) -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered,
                            defer: false)
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = !interactive
        // Keep the orb/bubbles out of screen captures sent to the model (and screenshots).
        // Preview mode keeps them capturable so the layout can be inspected.
        let preview = ProcessInfo.processInfo.environment["DOUBAO_HUD_PREVIEW"] == "1"
        panel.sharingType = preview ? .readOnly : .none
        panel.isMovableByWindowBackground = false
        panel.acceptsMouseMovedEvents = interactive
        return panel
    }

    private func ensurePanels() {
        if orbPanel == nil {
            let panel = makePanel(interactive: true, size: NSSize(width: 140, height: 100))
            orbView.frame = NSRect(x: 0, y: 0, width: 140, height: 100)
            orbView.autoresizingMask = [.width, .height]
            orbView.onHangup = onHangup
            panel.contentView = orbView
            orbPanel = panel
        }
        if bubblePanel == nil {
            let panel = makePanel(interactive: false, size: NSSize(width: 560, height: 40))
            bubbleView.frame = NSRect(x: 0, y: 0, width: 560, height: 40)
            bubbleView.autoresizingMask = [.width, .height]
            panel.contentView = bubbleView
            bubblePanel = panel
        }
    }

    func show() {
        ensurePanels()
        visible = true
        orbView.state = state
        bubbleView.state = state
        layout()
        bubblePanel?.orderFrontRegardless()
        orbPanel?.orderFrontRegardless()
        orbView.startAnimation()
    }

    func hide() {
        visible = false
        orbView.stopAnimation()
        orbPanel?.orderOut(nil)
        bubblePanel?.orderOut(nil)
        orbPanel?.contentView = nil
        bubblePanel?.contentView = nil
        orbPanel = nil
        bubblePanel = nil
    }

    func apply(_ display: HudDisplay) {
        state = display
        refresh()
    }

    func refresh() {
        guard visible else { return }
        orbView.state = state
        bubbleView.state = state
        orbView.needsDisplay = true
        bubbleView.needsDisplay = true
        layout()
    }

    private func layout() {
        guard visible, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let orbW: CGFloat = 140
        let orbH: CGFloat = 100
        let topMargin: CGFloat = 50
        let topY = screen.frame.maxY - topMargin
        let orbX = screen.frame.midX - orbW / 2
        orbPanel?.setFrame(NSRect(x: orbX, y: topY - orbH, width: orbW, height: orbH), display: true)

        let bubbleW: CGFloat = 560
        let bubbleH = max(32, bubbleView.preferredHeight())
        let bubbleX = screen.frame.midX - bubbleW / 2
        // Keep the status pill tucked right below the orb (screen top + 146).
        let bubbleTop = screen.frame.maxY - 146
        bubblePanel?.setFrame(NSRect(x: bubbleX, y: bubbleTop - bubbleH, width: bubbleW, height: bubbleH),
                              display: true)
        bubbleView.frame = NSRect(x: 0, y: 0, width: bubbleW, height: bubbleH)
    }
}


// MARK: - Enrollment recorder & window

final class VoiceprintRecorder {
    private var audioEngine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var tapInstalled = false
    private let lock = NSLock()
    private var buffer = Data()
    private var capturing = false
    private let targetBytes = VoiceprintEngine.inputSamples * 2

    func start() throws {
        stop()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        do {
            if !input.isVoiceProcessingEnabled {
                try input.setVoiceProcessingEnabled(true)
            }
        } catch {
            AppLog.log("enrollment AEC unavailable: \(error.localizedDescription)")
        }
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(domain: "DoubaoCall", code: 11,
                          userInfo: [NSLocalizedDescriptionKey: "没有可用的麦克风输入设备"])
        }
        guard let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                               sampleRate: 16000,
                                               channels: 1,
                                               interleaved: true),
              let monoInputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                  sampleRate: inputFormat.sampleRate,
                                                  channels: 1,
                                                  interleaved: false),
              let conv = AVAudioConverter(from: monoInputFormat, to: outputFormat) else {
            throw NSError(domain: "DoubaoCall", code: 12,
                          userInfo: [NSLocalizedDescriptionKey: "无法初始化录音转换器"])
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            guard let self = self else { return }
            self.lock.lock()
            let active = self.capturing
            self.lock.unlock()
            if !active { return }
            guard let mono = makeMonoFloatBuffer(from: buffer, format: monoInputFormat) else { return }
            let ratio = outputFormat.sampleRate / monoInputFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(mono.frameLength) * ratio) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
            var error: NSError?
            var provided = false
            let status = conv.convert(to: out, error: &error) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return mono
            }
            if status == .error { return }
            guard out.frameLength > 0, let ptr = out.int16ChannelData?[0] else { return }
            let data = Data(bytes: ptr, count: Int(out.frameLength) * MemoryLayout<Int16>.size)
            self.lock.lock()
            if self.capturing && self.buffer.count < self.targetBytes + 16000 {
                self.buffer.append(data)
            }
            self.lock.unlock()
        }
        engine.prepare()
        try engine.start()
        audioEngine = engine
        converter = conv
        tapInstalled = true
    }

    func beginSample() {
        lock.lock()
        buffer.removeAll(keepingCapacity: true)
        capturing = true
        lock.unlock()
    }

    func endSample() -> Data {
        lock.lock()
        capturing = false
        var out = buffer.prefix(targetBytes)
        if out.count < targetBytes {
            out.append(Data(count: targetBytes - out.count))
        }
        buffer.removeAll(keepingCapacity: true)
        lock.unlock()
        return Data(out)
    }

    func cancelSample() {
        lock.lock()
        capturing = false
        buffer.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func stop() {
        if let engine = audioEngine {
            if tapInstalled {
                engine.inputNode.removeTap(onBus: 0)
                tapInstalled = false
            }
            engine.stop()
        }
        audioEngine = nil
        converter = nil
        lock.lock()
        capturing = false
        buffer.removeAll(keepingCapacity: true)
        lock.unlock()
    }
}

final class EnrollmentWindowController: NSObject, NSWindowDelegate {
    private let engine: VoiceprintEngine
    private let recorder = VoiceprintRecorder()
    private var window: NSWindow!
    private var titleLabel: NSTextField!
    private var descLabel: NSTextField!
    private var promptLabel: NSTextField!
    private var statusLabel: NSTextField!
    private var hintLabel: NSTextField!
    private var progress: NSProgressIndicator!
    private var startButton: NSButton!
    private var closeButton: NSButton!

    private let prompts = [
        "请说：你好，我是这台电脑的主人。",
        "请说：今天天气真不错，帮我打开浏览器。",
        "请说：接下来请听我的声音操作电脑。",
    ]
    private var samples: [[Float]] = []
    private var runToken = 0
    private var phaseTimer: Timer?
    private var sampleStart: Date?

    var onSaved: (([Float], Float) -> Void)?
    var onClose: (() -> Void)?

    init(engine: VoiceprintEngine) {
        self.engine = engine
        super.init()
        buildWindow()
    }

    private func buildWindow() {
        let w: CGFloat = 540
        let h: CGFloat = 392
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                           styleMask: [.titled, .closable, .miniaturizable],
                           backing: .buffered,
                           defer: false)
        win.title = "录入机主声纹"
        win.isReleasedWhenClosed = false
        win.center()
        win.delegate = self
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let content = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        win.contentView = content

        func label(_ text: String, _ frame: NSRect, _ font: NSFont, _ color: NSColor, wrap: Bool = false) -> NSTextField {
            let field = wrap ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
            field.frame = frame
            field.font = font
            field.textColor = color
            if wrap {
                field.maximumNumberOfLines = 0
                field.lineBreakMode = .byWordWrapping
            }
            content.addSubview(field)
            return field
        }

        titleLabel = label("录入机主声纹", NSRect(x: 28, y: 338, width: 484, height: 28),
                           .systemFont(ofSize: 19, weight: .bold), .labelColor)
        descLabel = label("请用平常说话的音量和语速连续朗读 3 段话（每段约 2 秒）。建议在安静环境下，距离麦克风约一拳。声纹特征只保存在本机钥匙串中，不会上传。",
                          NSRect(x: 28, y: 272, width: 484, height: 54),
                          .systemFont(ofSize: 12.5), .secondaryLabelColor, wrap: true)
        promptLabel = label("点击「开始录入」后按屏幕提示朗读。",
                            NSRect(x: 28, y: 210, width: 484, height: 46),
                            .systemFont(ofSize: 16, weight: .semibold), .labelColor, wrap: true)
        statusLabel = label("准备就绪", NSRect(x: 28, y: 172, width: 484, height: 22),
                            .systemFont(ofSize: 13), .secondaryLabelColor)
        progress = NSProgressIndicator(frame: NSRect(x: 28, y: 142, width: 484, height: 10))
        progress.style = .bar
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = 1
        progress.doubleValue = 0
        content.addSubview(progress)
        hintLabel = label("提示：可在菜单栏随时开启或关闭「声纹锁」，也可以重新录入。",
                          NSRect(x: 28, y: 110, width: 484, height: 20),
                          .systemFont(ofSize: 11.5), .tertiaryLabelColor)
        startButton = NSButton(title: "开始录入", target: self, action: #selector(startClicked))
        startButton.bezelStyle = .rounded
        startButton.controlSize = .large
        startButton.keyEquivalent = "\r"
        startButton.frame = NSRect(x: 28, y: 48, width: 146, height: 36)
        content.addSubview(startButton)
        closeButton = NSButton(title: "关闭", target: self, action: #selector(closeClicked))
        closeButton.bezelStyle = .rounded
        closeButton.keyEquivalent = "\u{1b}"
        closeButton.frame = NSRect(x: 386, y: 48, width: 126, height: 36)
        content.addSubview(closeButton)
        window = win
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.center()
        window.level = .floating
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        cleanup()
        onClose?()
    }

    private func cleanup() {
        runToken += 1
        phaseTimer?.invalidate()
        phaseTimer = nil
        recorder.cancelSample()
        recorder.stop()
        startButton.isEnabled = true
    }

    @objc private func closeClicked() {
        window.close()
    }

    @objc private func startClicked() {
        runToken += 1
        let token = runToken
        samples.removeAll()
        progress.doubleValue = 0
        startButton.isEnabled = false
        startButton.title = "开始录入"
        promptLabel.stringValue = "正在准备麦克风…"
        statusLabel.stringValue = ""
        do {
            try recorder.start()
        } catch {
            statusLabel.stringValue = "麦克风启动失败：\(error.localizedDescription)"
            promptLabel.stringValue = "请检查麦克风权限后重试。"
            startButton.isEnabled = true
            return
        }
        runSample(index: 0, token: token)
    }

    private func runSample(index: Int, token: Int) {
        guard token == runToken, window.isVisible else { return }
        promptLabel.stringValue = "第 \(index + 1)/3 段 · \(prompts[index])"
        statusLabel.stringValue = "准备…"
        progress.doubleValue = Double(index) / 3.0
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self = self, token == self.runToken else { return }
            self.beginRecording(index: index, token: token)
        }
    }

    private func beginRecording(index: Int, token: Int) {
        guard token == runToken, window.isVisible else { return }
        recorder.beginSample()
        sampleStart = Date()
        statusLabel.stringValue = "正在录音… 0.0 / 2.0 秒"
        phaseTimer?.invalidate()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self = self, token == self.runToken, let start = self.sampleStart else { return }
            let elapsed = min(2.0, Date().timeIntervalSince(start))
            self.statusLabel.stringValue = String(format: "正在录音… %.1f / 2.0 秒", elapsed)
            self.progress.doubleValue = (Double(index) + elapsed / 2.0) / 3.0
        }
        RunLoop.main.add(timer, forMode: .common)
        phaseTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self = self, token == self.runToken else { return }
            self.finishRecording(index: index, token: token)
        }
    }

    private func finishRecording(index: Int, token: Int) {
        phaseTimer?.invalidate()
        phaseTimer = nil
        let pcm = recorder.endSample()
        guard let embedding = engine.embedding(pcm16: pcm) else {
            fail("声纹特征提取失败，请点击「重新录入」重试。")
            return
        }
        samples.append(embedding)
        progress.doubleValue = Double(index + 1) / 3.0
        if index + 1 < 3 {
            statusLabel.stringValue = "很好！准备下一段…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in
                guard let self = self, token == self.runToken else { return }
                self.runSample(index: index + 1, token: token)
            }
        } else {
            finishEnrollment()
        }
    }

    private func finishEnrollment() {
        recorder.stop()
        guard samples.count == 3, let template = voiceprintAverage(samples) else {
            fail("声纹特征提取失败，请点击「重新录入」重试。")
            return
        }
        let c01 = voiceprintCosine(samples[0], samples[1])
        let c02 = voiceprintCosine(samples[0], samples[2])
        let c12 = voiceprintCosine(samples[1], samples[2])
        let consistency = (c01 + c02 + c12) / 3.0
        progress.doubleValue = 1.0
        if consistency < 0.35 {
            promptLabel.stringValue = "这次录入的 3 段声音差异较大，请点击「重新录入」再试一次。"
            statusLabel.stringValue = String(format: "样本一致度 %.2f（建议 ≥ 0.35）", consistency)
            startButton.title = "重新录入"
            startButton.isEnabled = true
            return
        }
        Keychain.saveVoiceprint(template)
        promptLabel.stringValue = "录入成功！声纹锁已开启，只有你的声音能驱动豆包。"
        statusLabel.stringValue = String(format: "样本一致度 %.2f · 声纹已保存到本机钥匙串", consistency)
        startButton.title = "重新录入"
        startButton.isEnabled = true
        AppLog.log(String(format: "voiceprint enrolled consistency=%.3f", consistency))
        onSaved?(template, consistency)
    }

    private func fail(_ message: String) {
        recorder.stop()
        promptLabel.stringValue = message
        statusLabel.stringValue = ""
        startButton.title = "重新录入"
        startButton.isEnabled = true
    }
}

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let backend = Backend()
    private let media = MediaController()
    private let player = PcmPlayer()
    private let hud = FloatingHUD()
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var startItem: NSMenuItem!
    private var controlItem: NSMenuItem!
    private var micItem: NSMenuItem!
    private var voiceItem: NSMenuItem!
    private var voiceprintItem: NSMenuItem!
    private var enrollItem: NSMenuItem!

    private var backendReady = false
    private var starting = false
    private var active = false
    private var sessionId: String?
    private var eventStream: EventStream?
    private var callTimer: Timer?
    private var callStartedAt = Date()
    private var controlEnabled = true
    private var voiceEnabled = true

    private let voiceprintThreshold: Float = 0.35
    private var voiceprintEnabled = false
    private var voiceprintEngine: VoiceprintEngine?
    private var enrollmentController: EnrollmentWindowController?
    private var assistantResponseActive = false
    private var lastAssistantAudioAt: TimeInterval = 0
    private var suppressTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        voiceEnabled = UserDefaults.standard.object(forKey: "doubao_voice_enabled") as? Bool ?? true
        voiceprintEnabled = UserDefaults.standard.object(forKey: "voiceprint_enabled") as? Bool ?? false
        setupMenu()
        hud.onHangup = { [weak self] in
            DispatchQueue.main.async { self?.endCall(sendClose: true) }
        }
        media.onVoiceprintVerifying = { [weak self] in
            self?.flashHudAction("🔒 正在验证声纹…", duration: 2.0)
        }
        media.onVoiceprintVerified = { [weak self] in
            self?.flashHudAction("🔓 声纹验证通过", duration: 2.0)
        }
        media.onVoiceprintRejected = { [weak self] cos in
            AppLog.log(String(format: "voiceprint gate rejected cos=%.3f", cos))
            self?.flashHudAction("🔒 未识别到机主，已静音", duration: 2.5)
        }
        if ProcessInfo.processInfo.environment["DOUBAO_HUD_PREVIEW"] == "1" {
            hud.apply(HudDisplay(active: true,
                                 status: "豆包正在说话…",
                                 kind: "speaking",
                                 speaker: "assistant",
                                 text: "你好呀，我现在能看到你的屏幕了，需要我帮你点哪里或者操作什么，直接跟我说就行。",
                                 action: "",
                                 timerText: "01:23"))
            hud.show()
            return
        }
        if ProcessInfo.processInfo.environment["DOUBAO_ENROLL_PREVIEW"] == "1" {
            if let engine = ensureVoiceprintEngine() {
                let controller = EnrollmentWindowController(engine: engine)
                enrollmentController = controller
                controller.show()
            }
            return
        }
        backend.start { [weak self] ok in
            guard let self = self else { return }
            self.backendReady = ok
            self.updateMenu()
            if !ok {
                self.showAlert("本地服务启动失败",
                               "无法启动内置的 Python 本地服务。请确认已安装 python3，并查看日志：\n\(AppLog.fileURL.path)")
            }
        }
        AppLog.log("DoubaoCall launched")
    }

    func applicationWillTerminate(_ notification: Notification) {
        if active || sessionId != nil {
            endCall(sendClose: true)
        }
        backend.stop()
    }

    // MARK: menu

    private func setupMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusIcon()
        let m = NSMenu()
        startItem = NSMenuItem(title: "开始屏幕通话", action: #selector(onStartItem), keyEquivalent: "")
        startItem.target = self
        m.addItem(startItem)
        controlItem = NSMenuItem(title: "暂停豆包操作", action: #selector(onToggleControl), keyEquivalent: "")
        controlItem.target = self
        m.addItem(controlItem)
        micItem = NSMenuItem(title: "麦克风静音", action: #selector(onToggleMic), keyEquivalent: "")
        micItem.target = self
        m.addItem(micItem)
        voiceItem = NSMenuItem(title: "豆包语音播报", action: #selector(onToggleVoice), keyEquivalent: "")
        voiceItem.target = self
        m.addItem(voiceItem)
        m.addItem(NSMenuItem.separator())
        voiceprintItem = NSMenuItem(title: "声纹锁（仅识别机主）", action: #selector(onToggleVoiceprint), keyEquivalent: "")
        voiceprintItem.target = self
        m.addItem(voiceprintItem)
        enrollItem = NSMenuItem(title: "录入机主声纹…", action: #selector(onEnrollVoiceprint), keyEquivalent: "")
        enrollItem.target = self
        m.addItem(enrollItem)
        m.addItem(NSMenuItem.separator())
        let keyItem = NSMenuItem(title: "设置 API Key…", action: #selector(onSettings), keyEquivalent: "")
        keyItem.target = self
        m.addItem(keyItem)
        let logItem = NSMenuItem(title: "打开日志", action: #selector(onOpenLog), keyEquivalent: "")
        logItem.target = self
        m.addItem(logItem)
        let permItem = NSMenuItem(title: "打开权限设置…", action: #selector(onOpenPermissions), keyEquivalent: "")
        permItem.target = self
        m.addItem(permItem)
        m.addItem(NSMenuItem.separator())
        let quitItem = NSMenuItem(title: "退出豆包通话", action: #selector(onQuit), keyEquivalent: "q")
        quitItem.target = self
        m.addItem(quitItem)
        statusItem.menu = m
        menu = m
        updateMenu()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        if let baseIcon = NSApp.applicationIconImage ?? NSImage(named: "AppIcon") {
            let icon = (baseIcon.copy() as? NSImage) ?? baseIcon
            icon.size = NSSize(width: 18, height: 18)
            icon.isTemplate = false
            button.image = icon
            button.imageScaling = .scaleProportionallyDown
            button.title = ""
        } else {
            let name = active ? "phone.down.fill" : "video.fill"
            if let image = NSImage(systemSymbolName: name, accessibilityDescription: "豆包通话") {
                image.isTemplate = true
                button.image = image
                button.title = ""
            } else {
                button.title = active ? "挂断" : "豆包"
            }
        }
        button.toolTip = active ? "豆包通话进行中 · 点击屏幕上的豆包球可挂断" : "豆包通话"
    }

    private func updateMenu() {
        guard startItem != nil else { return }
        if starting {
            startItem.title = "正在准备…"
        } else if active {
            startItem.title = "挂断通话"
        } else {
            startItem.title = "开始屏幕通话"
        }
        startItem.isEnabled = active || (backendReady && !starting)
        controlItem.isEnabled = active
        controlItem.title = controlEnabled ? "暂停豆包操作" : "恢复豆包操作"
        micItem.isEnabled = active
        micItem.state = media.isMuted ? .on : .off
        voiceItem.state = voiceEnabled ? .on : .off
        voiceprintItem.state = voiceprintEnabled ? .on : .off
        voiceprintItem.isEnabled = !active && !starting
        enrollItem.isEnabled = !active && !starting
    }

    // MARK: alerts & settings

    private func showAlert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "好的")
        alert.runModal()
    }

    private func promptApiKey(completion: @escaping () -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "设置豆包 API Key"
        alert.informativeText = "在火山引擎「豆包语音」控制台创建 API Key，并确保已开通 SeedRealtime 实时音视频通话服务。\nKey 只保存在本机钥匙串中。"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = "粘贴 API Key"
        let existing = Keychain.load()
        if !existing.isEmpty { field.stringValue = existing }
        alert.accessoryView = field
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            let key = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if key.isEmpty {
                showAlert("API Key 不能为空", "请重新设置 API Key。")
                return
            }
            Keychain.save(key)
            AppLog.log("API key saved to Keychain")
            completion()
        }
    }

    private func fatalMessage(_ failure: ApiFailure) -> String {
        var lines = [failure.message]
        let p = failure.payload
        if let status = p["status"] as? String, !status.isEmpty {
            lines.append("状态：\(status)")
        }
        if let logid = p["logid"] as? String, !logid.isEmpty {
            lines.append("logid：\(logid)")
        }
        if let body = p["body"] as? String, !body.isEmpty {
            lines.append("详情：\(String(body.prefix(600)))")
        }
        let joined = lines.joined(separator: "\n")
        if joined.range(of: "401|403|Unauthorized|Forbidden|invalid|permission|denied",
                        options: [.regularExpression, .caseInsensitive]) != nil {
            return joined + "\n\n请确认 API Key 来自「豆包语音」控制台的 API Key 管理，且与已开通 SeedRealtime 的项目一致。"
        }
        return joined
    }

    // MARK: call lifecycle

    @objc private func onStartItem() {
        if active {
            endCall(sendClose: true)
        } else {
            startCall()
        }
    }

    private func startCall() {
        guard !active, !starting, backendReady else { return }
        let key = Keychain.load()
        apiCall(base: backend.baseURL, path: "/api/config", timeout: 3) { [weak self] result in
            guard let self = self else { return }
            DispatchQueue.main.async {
                guard case .success(let cfg) = result else {
                    self.showAlert("本地服务未就绪", "无法读取本地服务配置。")
                    return
                }
                let hasEnvKey = (cfg["has_env_key"] as? Bool) ?? false
                if key.isEmpty && !hasEnvKey {
                    self.promptApiKey { self.startCall() }
                    return
                }
                if let control = cfg["control"] as? [String: Any] {
                    if (control["available"] as? Bool) == false {
                        let err = (control["error"] as? String) ?? "缺少 skyctl 辅助工具"
                        self.showAlert("鼠标键盘控制不可用", "豆包将无法点击或输入。\n\(err)")
                        return
                    }
                    if (control["trusted"] as? Bool) == false {
                        NSApp.activate(ignoringOtherApps: true)
                        let alert = NSAlert()
                        alert.messageText = "辅助功能未授权"
                        alert.informativeText = "豆包可以看到屏幕并和你对话，但点击、输入等操作会被 macOS 拦截。\n\n请到「系统设置 → 隐私与安全性 → 辅助功能」勾选 DoubaoCall，然后重新打开 App。\n\n是否仍要继续通话？"
                        alert.addButton(withTitle: "继续通话")
                        alert.addButton(withTitle: "取消")
                        if alert.runModal() != .alertFirstButtonReturn { return }
                    }
                }
                if self.voiceprintEnabled {
                    guard Keychain.loadVoiceprint() != nil,
                          self.ensureVoiceprintEngine(showError: true) != nil else {
                        self.showAlert("声纹锁未就绪", "还没有可用的机主声纹，请先在菜单栏「录入机主声纹…」中完成录入，或关闭声纹锁后再开始通话。")
                        return
                    }
                }
                self.beginPreparing(key: key)
            }
        }
    }

    private func requestMicPermission(_ completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        default:
            completion(false)
        }
    }

    private func beginPreparing(key: String) {
        starting = true
        updateMenu()
        requestMicPermission { [weak self] granted in
            guard let self = self else { return }
            guard granted else {
                self.starting = false
                self.updateMenu()
                self.showAlert("需要麦克风权限",
                               "请到「系统设置 → 隐私与安全性 → 麦克风」中允许 DoubaoCall 使用麦克风，然后重试。")
                return
            }
            self.media.prepareScreen { result in
                switch result {
                case .failure(let failure):
                    self.starting = false
                    self.updateMenu()
                    self.showAlert("无法开始屏幕通话", failure.message)
                case .success:
                    do {
                        try self.media.startMic()
                    } catch {
                        self.media.stopAll()
                        self.starting = false
                        self.updateMenu()
                        self.showAlert("无法使用麦克风", error.localizedDescription)
                        return
                    }
                    let body: [String: Any] = ["api_key": key, "mode": "screen"]
                    apiCall(base: self.backend.baseURL,
                            path: "/api/start",
                            method: "POST",
                            body: body,
                            timeout: 35) { [weak self] result in
                        guard let self = self else { return }
                        DispatchQueue.main.async {
                            self.starting = false
                            switch result {
                            case .failure(let failure):
                                self.media.stopAll()
                                self.updateMenu()
                                self.showAlert("连接豆包失败", self.fatalMessage(failure))
                            case .success(let data):
                                guard let sid = data["session_id"] as? String else {
                                    self.media.stopAll()
                                    self.updateMenu()
                                    self.showAlert("连接豆包失败", "本地服务没有返回 session_id")
                                    return
                                }
                                self.beginActiveCall(sessionId: sid)
                            }
                        }
                    }
                }
            }
        }
    }

    private func beginActiveCall(sessionId sid: String) {
        sessionId = sid
        active = true
        controlEnabled = true
        callStartedAt = Date()
        media.isMuted = false
        if voiceprintEnabled, let template = Keychain.loadVoiceprint(),
           let engine = voiceprintEngine {
            media.configureVoiceprint(engine: engine, template: template, threshold: voiceprintThreshold)
        } else {
            media.configureVoiceprint(engine: nil, template: nil, threshold: voiceprintThreshold)
            if voiceprintEnabled {
                AppLog.log("voiceprint enabled but template/engine missing; starting without voice lock")
            }
        }
        hud.apply(HudDisplay(active: true,
                             status: "正在接通…",
                             kind: "busy",
                             speaker: "",
                             text: "",
                             action: "",
                             timerText: "00:00"))
        hud.show()
        startCallTimer()
        startSuppressionTimer()
        startEventStream(sid)
        media.startFrameLoop(sessionId: sid, baseURL: backend.baseURL)
        media.startAudioSending(sessionId: sid, baseURL: backend.baseURL) { [weak self] in
            DispatchQueue.main.async { self?.handleSessionLost() }
        }
        updateStatusIcon()
        updateMenu()
        AppLog.log("call started session=\(sid) voiceprint=\(voiceprintEnabled)")
    }

    private func startCallTimer() {
        callTimer?.invalidate()
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, self.active else { return }
            self.hud.state.timerText = self.fmtDuration(Date().timeIntervalSince(self.callStartedAt))
            self.hud.refresh()
        }
        RunLoop.main.add(t, forMode: .common)
        callTimer = t
    }

    private func startSuppressionTimer() {
        suppressTimer?.invalidate()
        assistantResponseActive = false
        lastAssistantAudioAt = 0
        media.isAssistantSuppressed = false
        let t = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
            guard let self = self, self.active else { return }
            let now = ProcessInfo.processInfo.systemUptime
            // Safety: some responses never emit response.done; clear the hold once
            // no audio is audible and no new audio chunks have arrived.
            if self.assistantResponseActive && !self.player.isAudiblyPlaying {
                if self.lastAssistantAudioAt == 0 || now - self.lastAssistantAudioAt > 0.6 {
                    self.assistantResponseActive = false
                }
            }
            let suppress = self.assistantResponseActive || self.player.isAudiblyPlaying
            if self.media.isAssistantSuppressed != suppress {
                self.media.isAssistantSuppressed = suppress
            }
        }
        RunLoop.main.add(t, forMode: .common)
        suppressTimer = t
    }

    private func stopSuppressionTimer() {
        suppressTimer?.invalidate()
        suppressTimer = nil
        assistantResponseActive = false
        lastAssistantAudioAt = 0
        media.isAssistantSuppressed = false
    }

    private func fmtDuration(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private func startEventStream(_ sid: String) {
        eventStream?.stop()
        let stream = EventStream()
        stream.onEvent = { [weak self] msg in self?.handleEvent(msg) }
        stream.onDisconnect = { [weak self] _ in
            guard let self = self, self.active else { return }
            self.endCall(sendClose: false)
            self.showAlert("与服务断开", "本地服务连接中断，请重新开始通话。")
        }
        eventStream = stream
        guard let url = URL(string: "\(backend.baseURL)/api/events?session_id=\(sid)") else { return }
        stream.start(url: url)
    }

    private func handleSessionLost() {
        guard active else { return }
        endCall(sendClose: false)
        showAlert("通话已断开", "本地服务会话已结束，请重新开始通话。")
    }

    private func endCall(sendClose: Bool) {
        guard active || sessionId != nil else { return }
        let sid = sessionId
        active = false
        sessionId = nil
        callTimer?.invalidate()
        callTimer = nil
        stopSuppressionTimer()
        eventStream?.stop()
        eventStream = nil
        media.stopAll()
        player.stop()
        hud.hide()
        if sendClose, let sid = sid {
            apiCall(base: backend.baseURL,
                    path: "/api/close",
                    method: "POST",
                    body: ["session_id": sid],
                    timeout: 3) { _ in }
        }
        updateStatusIcon()
        updateMenu()
        AppLog.log("call ended")
    }

    // MARK: events

    private func handleEvent(_ msg: [String: Any]) {
        guard let type = msg["type"] as? String else { return }
        switch type {
        case "local.connected":
            AppLog.log("connected upstream logid=\(msg["logid"] as? String ?? "-")")
        case "tool.call":
            let name = (msg["name"] as? String) ?? ""
            let args = (msg["arguments"] as? [String: Any]) ?? [:]
            let result = (msg["result"] as? [String: Any]) ?? [:]
            hud.state.action = formatToolCall(name: name, args: args, result: result)
            hud.refresh()
        case "nudge":
            let text = (msg["message"] as? String) ?? "自动要求豆包继续执行"
            hud.state.action = "🔁 \(text)"
            hud.refresh()
        case "nudge.limit":
            hud.state.action = "⚠️ \((msg["message"] as? String) ?? "自动重试已达上限")"
            hud.refresh()
        case "nudge.error":
            hud.state.action = "⚠️ 自动重试触发失败"
            hud.refresh()
        case "local.error":
            let failure = ApiFailure(message: (msg["message"] as? String) ?? "连接出错", payload: msg)
            endCall(sendClose: true)
            showAlert("连接失败", fatalMessage(failure))
        case "local.closed":
            if active { endCall(sendClose: false) }
        case "upstream":
            if let evt = msg["event"] as? [String: Any] {
                handleUpstream(evt)
            }
        default:
            break
        }
    }

    private func eventText(_ evt: [String: Any]) -> String {
        for key in ["text", "delta", "transcript", "content"] {
            if let s = evt[key] as? String, !s.isEmpty { return s }
        }
        return ""
    }

    private func handleUpstream(_ evt: [String: Any]) {
        let mtype = (evt["type"] as? String) ?? ""
        switch mtype {
        case "session.created":
            hud.state.status = "聆听中…"
            hud.state.kind = "listening"
            hud.refresh()
        case "conversation.item.input_audio_transcription.started":
            hud.state.speaker = "user"
            hud.state.text = ""
            hud.state.action = ""
            hud.state.status = "聆听中…"
            hud.state.kind = "listening"
            hud.refresh()
        case "conversation.item.input_audio_transcription.delta":
            let text = eventText(evt)
            if !text.isEmpty {
                hud.state.speaker = "user"
                hud.state.text = text
                hud.refresh()
            }
        case "conversation.item.input_audio_transcription.completed":
            let text = eventText(evt)
            if !text.isEmpty {
                hud.state.speaker = "user"
                hud.state.text = text
            }
            hud.state.status = "豆包在想…"
            hud.state.kind = "thinking"
            hud.refresh()
        case "conversation.item.input_audio_transcription.failed":
            hud.state.action = "语音识别失败，请再说一次"
            hud.refresh()
        case "response.created":
            assistantResponseActive = voiceEnabled
            lastAssistantAudioAt = ProcessInfo.processInfo.systemUptime
            if voiceEnabled { media.isAssistantSuppressed = true }
            hud.state.speaker = "assistant"
            hud.state.text = ""
            hud.state.action = ""
            hud.state.status = "豆包正在说话…"
            hud.state.kind = "speaking"
            hud.refresh()
        case "response.output_text.delta":
            let text = eventText(evt)
            if !text.isEmpty {
                if hud.state.speaker != "assistant" {
                    hud.state.speaker = "assistant"
                    hud.state.text = ""
                }
                hud.state.text += text
                hud.refresh()
            }
        case "response.output_text.done":
            let text = eventText(evt)
            if !text.isEmpty {
                hud.state.speaker = "assistant"
                hud.state.text = text
                hud.refresh()
            }
        case "response.output_audio.started":
            if voiceEnabled {
                assistantResponseActive = true
                lastAssistantAudioAt = ProcessInfo.processInfo.systemUptime
                media.isAssistantSuppressed = true
            }
        case "response.output_audio.delta":
            let audio = (evt["audio"] as? String) ?? (evt["delta"] as? String) ?? ""
            if voiceEnabled && !audio.isEmpty {
                lastAssistantAudioAt = ProcessInfo.processInfo.systemUptime
                player.play(base64: audio)
            }
        case "response.output_audio.done":
            assistantResponseActive = false
        case "response.canceled":
            assistantResponseActive = false
            lastAssistantAudioAt = 0
            player.stop()
            hud.state.status = "聆听中…"
            hud.state.kind = "listening"
            hud.refresh()
        case "response.done":
            assistantResponseActive = false
            lastAssistantAudioAt = 0
            hud.state.status = "聆听中…"
            hud.state.kind = "listening"
            hud.refresh()
        case "error":
            hud.state.action = "⚠️ 豆包返回错误"
            hud.refresh()
            AppLog.log("upstream error: \(evt)")
        default:
            break
        }
    }

    private func fmtNum(_ value: Any?) -> String {
        if let n = value as? NSNumber { return String(format: "%.0f", n.doubleValue) }
        if let s = value as? String { return s }
        return "?"
    }

    private func formatToolCall(name: String, args: [String: Any], result: [String: Any]) -> String {
        let ok = (result["ok"] as? Bool) ?? true
        let bad = ok ? "" : "（未执行：\((result["error"] as? String) ?? "未知错误")）"
        let tick = ok ? " ✓" : ""
        switch name {
        case "screen_click":
            let clicked = (result["clicked"] as? [String: Any]) ?? [:]
            let ct = ((clicked["click_type"] as? String) ?? (args["click_type"] as? String) ?? "left").lowercased()
            let verb = ct == "double" ? "双击" : (ct == "right" ? "右键" : "点击")
            let x = fmtNum(clicked["x"] ?? args["x"])
            let y = fmtNum(clicked["y"] ?? args["y"])
            return "🖱 \(verb)屏幕 (\(x), \(y))\(tick)\(bad)"
        case "screen_type":
            let t = (args["text"] as? String) ?? ""
            let short = t.count > 24 ? String(t.prefix(24)) + "…" : t
            return "⌨️ 输入「\(short)」\(tick)\(bad)"
        case "screen_key":
            return "⌨️ 按键 \((args["key"] as? String) ?? "?")\(tick)\(bad)"
        case "screen_scroll":
            return "🖱 滚动\(tick)\(bad)"
        case "screen_move":
            let moved = (result["moved"] as? [String: Any]) ?? [:]
            return "🖱 移动鼠标到 (\(fmtNum(moved["x"] ?? args["x"])), \(fmtNum(moved["y"] ?? args["y"])))\(tick)\(bad)"
        case "screen_drag":
            let dragged = (result["dragged"] as? [String: Any]) ?? [:]
            return "🖱 拖拽到 \(dragged["to"] ?? args["x2"] ?? "?")\(tick)\(bad)"
        case "screen_open_app":
            return "📂 打开「\((args["name"] as? String) ?? "?")」\(tick)\(bad)"
        case "screen_gesture":
            let names: [String: String] = [
                "mission_control": "调度中心", "app_expose": "应用窗口",
                "space_left": "左桌面", "space_right": "右桌面", "app_list": "应用列表",
                "launchpad": "应用列表", "spotlight": "搜索框", "back": "后退", "forward": "前进",
            ]
            let g = ((result["gesture"] as? String) ?? (args["gesture"] as? String) ?? "").lowercased()
            return "✋ \(names[g] ?? (g.isEmpty ? "手势" : g))\(tick)\(bad)"
        case "screen_wait":
            return "👀 查看屏幕"
        default:
            return "🔧 \(name)\(tick)\(bad)"
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem === startItem {
            return active || (backendReady && !starting)
        }
        if menuItem === controlItem || menuItem === micItem {
            return active
        }
        if menuItem === voiceprintItem || menuItem === enrollItem {
            return !active && !starting
        }
        return true
    }

    // MARK: voiceprint helpers

    private func flashHudAction(_ text: String, duration: Double) {
        guard active else { return }
        hud.state.action = text
        hud.refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self = self, self.active, self.hud.state.action == text else { return }
            self.hud.state.action = ""
            self.hud.refresh()
        }
    }

    private func ensureVoiceprintEngine(showError: Bool = true) -> VoiceprintEngine? {
        if voiceprintEngine == nil {
            voiceprintEngine = VoiceprintEngine.bundled()
            if voiceprintEngine == nil {
                AppLog.log("voiceprint engine failed to load")
                if showError {
                    showAlert("声纹模型不可用", "内置声纹模型加载失败，请重新构建 App（./build_app.sh）后再试。")
                }
            }
        }
        return voiceprintEngine
    }

    private func startEnrollment() {
        guard !active, !starting else {
            showAlert("请先挂断通话", "请先挂断当前通话，再录入或重新录入机主声纹。")
            return
        }
        guard let engine = ensureVoiceprintEngine() else { return }
        if let existing = enrollmentController {
            existing.show()
            return
        }
        requestMicPermission { [weak self] granted in
            guard let self = self else { return }
            guard granted else {
                self.showAlert("需要麦克风权限",
                               "请到「系统设置 → 隐私与安全性 → 麦克风」中允许 DoubaoCall 使用麦克风，然后重试。")
                return
            }
            let controller = EnrollmentWindowController(engine: engine)
            controller.onSaved = { [weak self] _, _ in
                guard let self = self else { return }
                self.voiceprintEnabled = true
                UserDefaults.standard.set(true, forKey: "voiceprint_enabled")
                self.updateMenu()
            }
            controller.onClose = { [weak self] in
                self?.enrollmentController = nil
            }
            self.enrollmentController = controller
            controller.show()
        }
    }

    @objc private func onToggleVoiceprint() {
        guard !active, !starting else {
            showAlert("通话进行中", "请先挂断通话，再切换声纹锁。")
            return
        }
        if voiceprintEnabled {
            voiceprintEnabled = false
            UserDefaults.standard.set(false, forKey: "voiceprint_enabled")
            updateMenu()
            return
        }
        guard Keychain.loadVoiceprint() != nil else {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "还没有录入机主声纹"
            alert.informativeText = "开启声纹锁前需要先录入你的声纹（约 10 秒）。现在开始录入吗？"
            alert.addButton(withTitle: "现在录入")
            alert.addButton(withTitle: "取消")
            if alert.runModal() == .alertFirstButtonReturn {
                startEnrollment()
            }
            return
        }
        guard ensureVoiceprintEngine() != nil else { return }
        voiceprintEnabled = true
        UserDefaults.standard.set(true, forKey: "voiceprint_enabled")
        updateMenu()
    }

    @objc private func onEnrollVoiceprint() {
        startEnrollment()
    }

    // MARK: menu actions

    @objc private func onToggleControl() {
        guard active, let sid = sessionId else { return }
        let next = !controlEnabled
        apiCall(base: backend.baseURL,
                path: "/api/control",
                method: "POST",
                body: ["session_id": sid, "enabled": next],
                timeout: 4) { [weak self] result in
            guard let self = self else { return }
            DispatchQueue.main.async {
                if case .success = result {
                    self.controlEnabled = next
                    self.updateMenu()
                    self.hud.state.action = next ? "✅ 已恢复豆包操作" : "⏸ 已暂停豆包操作"
                    self.hud.refresh()
                }
            }
        }
    }

    @objc private func onToggleMic() {
        guard active else { return }
        media.isMuted = !media.isMuted
        updateMenu()
        hud.state.action = media.isMuted ? "🎙 麦克风已静音" : "🎙 麦克风已恢复"
        hud.refresh()
        AppLog.log("mic muted=\(media.isMuted)")
    }

    @objc private func onToggleVoice() {
        voiceEnabled.toggle()
        UserDefaults.standard.set(voiceEnabled, forKey: "doubao_voice_enabled")
        if !voiceEnabled { player.stop() }
        updateMenu()
    }

    @objc private func onSettings() {
        promptApiKey {}
    }

    @objc private func onOpenLog() {
        AppLog.open()
    }

    @objc private func onOpenPermissions() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func onQuit() {
        if active || sessionId != nil {
            endCall(sendClose: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            self.backend.stop()
            NSApp.terminate(nil)
        }
    }
}

// MARK: - main

@main
enum DoubaoCallMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
