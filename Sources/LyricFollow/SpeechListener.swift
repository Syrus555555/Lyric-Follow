import Foundation
import AVFoundation
import Speech
import CoreAudio
import AudioToolbox

struct AudioInputDevice: Identifiable, Hashable {
    let id: AudioDeviceID   // 0 = system default
    let name: String
}

enum AudioDevices {
    static func inputDevices() -> [AudioInputDevice] {
        var result = [AudioInputDevice(id: 0, name: "System Default Input")]
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return result }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return result }

        for id in ids where inputChannelCount(id) > 0 {
            result.append(AudioInputDevice(id: id, name: deviceName(id)))
        }
        return result
    }

    static func inputChannelCount(_ id: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                              mScope: kAudioDevicePropertyScopeInput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func deviceName(_ id: AudioDeviceID) -> String {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name)
        guard status == noErr, let n = name?.takeRetainedValue() else { return "Device \(id)" }
        return n as String
    }

    static func setInputDevice(_ id: AudioDeviceID, on input: AVAudioInputNode) throws {
        guard let unit = input.audioUnit else { throw ListenerError.deviceSelect }
        var dev = id
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
        if status != noErr { throw ListenerError.deviceSelect }
    }
}

enum ListenerError: LocalizedError {
    case unsupportedLocale, recognizerUnavailable, noInput, deviceSelect
    var errorDescription: String? {
        switch self {
        case .unsupportedLocale: return "Speech recognition doesn't support that language."
        case .recognizerUnavailable: return "Speech recognizer is unavailable right now (check Siri/Dictation is enabled)."
        case .noInput: return "The selected input has no audio channels."
        case .deviceSelect: return "Couldn't select that audio input device."
        }
    }
}

/// Receives audio on the realtime thread, down-mixes to mono and forwards it to the active request.
final class BufferSink: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var channel: Int = -1          // -1 = mix all channels
    private var lastLevel = CFAbsoluteTimeGetCurrent()
    var onLevel: (@Sendable (Float) -> Void)?

    func setRequest(_ r: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock(); request = r; lock.unlock()
    }
    func setChannel(_ c: Int) {
        lock.lock(); channel = c; lock.unlock()
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let req = request
        let ch = channel
        lock.unlock()

        let mono = Self.mono(buffer, channel: ch) ?? buffer
        req?.append(mono)

        let now = CFAbsoluteTimeGetCurrent()
        if now - lastLevel > 0.08, let data = mono.floatChannelData {
            lastLevel = now
            let n = Int(mono.frameLength)
            var sum: Float = 0
            for i in 0..<n { let v = data[0][i]; sum += v * v }
            onLevel?(n > 0 ? sqrt(sum / Float(n)) : 0)
        }
    }

    static func mono(_ buffer: AVAudioPCMBuffer, channel: Int) -> AVAudioPCMBuffer? {
        let chans = Int(buffer.format.channelCount)
        guard chans > 1, let src = buffer.floatChannelData,
              let fmt = AVAudioFormat(standardFormatWithSampleRate: buffer.format.sampleRate, channels: 1),
              let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: buffer.frameLength),
              let dst = out.floatChannelData?[0] else { return nil }
        out.frameLength = buffer.frameLength
        let n = Int(buffer.frameLength)
        if channel >= 0 && channel < chans {
            for i in 0..<n { dst[i] = src[channel][i] }
        } else {
            let scale = 1 / Float(chans)
            for i in 0..<n {
                var s: Float = 0
                for c in 0..<chans { s += src[c][i] }
                dst[i] = s * scale
            }
        }
        return out
    }
}

/// Continuous speech recognition from a chosen input. Recognition is done in rolling
/// segments (Apple's recognizer is designed for short utterances), each of which reports
/// partial words and is "committed" when it ends.
@MainActor
final class SpeechListener {
    var onWords: (([String]) -> Void)?      // live words of the current segment
    var onCommit: (([String]) -> Void)?     // final words of a segment that just ended
    var onLevel: ((Float) -> Void)?
    var onStatus: ((String) -> Void)?

    var contextualStrings: [String] = []
    var preferOnDevice = true
    private(set) var isRunning = false
    private(set) var inputChannels = 0
    private(set) var usingOnDevice = false

    private var engine: AVAudioEngine?
    private var recognizer: SFSpeechRecognizer?
    private let sink = BufferSink()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var segmentID = 0
    private var segmentWords: [String] = []
    private var segmentStart = Date()
    private var lastWordChange = Date()
    private var rotateTimer: Timer?
    private let segmentLength: TimeInterval = 35

    static func requestPermissions() async -> String? {
        let speech: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
        }
        guard speech == .authorized else {
            return "Speech Recognition permission is off. Turn it on in System Settings → Privacy & Security → Speech Recognition."
        }
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        guard mic else {
            return "Microphone permission is off. Turn it on in System Settings → Privacy & Security → Microphone."
        }
        return nil
    }

    static func requestMicrophonePermission() async -> String? {
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        return mic ? nil : "Microphone permission is off. Turn it on in System Settings → Privacy & Security → Microphone."
    }

    func setChannel(_ c: Int) { sink.setChannel(c) }

    func start(localeID: String, deviceID: AudioDeviceID, channel: Int) throws {
        stop()
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: localeID)) else { throw ListenerError.unsupportedLocale }
        guard rec.isAvailable else { throw ListenerError.recognizerUnavailable }
        recognizer = rec
        usingOnDevice = preferOnDevice && rec.supportsOnDeviceRecognition

        let engine = AVAudioEngine()
        let input = engine.inputNode
        if deviceID != 0 { try AudioDevices.setInputDevice(deviceID, on: input) }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw ListenerError.noInput }
        inputChannels = Int(format.channelCount)

        sink.setChannel(channel)
        sink.onLevel = { [weak self] level in
            Task { @MainActor in self?.onLevel?(level) }
        }
        Self.installTap(on: input, format: format, sink: sink)

        engine.prepare()
        try engine.start()
        self.engine = engine
        isRunning = true
        beginSegment()

        rotateTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkRotate() }
        }
        onStatus?(usingOnDevice ? "Listening (on-device recognition)" : "Listening (Apple server recognition)")
    }

    func stop() {
        isRunning = false
        rotateTimer?.invalidate()
        rotateTimer = nil
        sink.setRequest(nil)
        task?.cancel()
        task = nil
        request?.endAudio()
        request = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        segmentWords = []
    }

    /// Ask the recognizer to restart (e.g. to pick up new contextual strings).
    func restartSegment() {
        guard isRunning else { return }
        commitAndRestart(delay: 0)
    }

    // MARK: - Segments

    private func beginSegment() {
        guard isRunning, let rec = recognizer else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        if usingOnDevice { req.requiresOnDeviceRecognition = true }
        req.addsPunctuation = false
        if !contextualStrings.isEmpty { req.contextualStrings = contextualStrings }

        segmentID += 1
        let id = segmentID
        segmentWords = []
        segmentStart = Date()
        lastWordChange = Date()
        request = req
        sink.setRequest(req)
        task = Self.makeTask(rec, req) { [weak self] text, isFinal, errorText in
            Task { @MainActor in
                self?.handle(segment: id, text: text, isFinal: isFinal, errorText: errorText)
            }
        }
    }

    private func handle(segment id: Int, text: String?, isFinal: Bool, errorText: String?) {
        guard id == segmentID, isRunning else { return }   // ignore stale segments
        if let text {
            let w = LyricText.words(text)
            if w != segmentWords {
                segmentWords = w
                lastWordChange = Date()
                onWords?(w)
            }
        }
        if isFinal || errorText != nil {
            let quickFailure = errorText != nil && Date().timeIntervalSince(segmentStart) < 1.0
            if quickFailure, let errorText { onStatus?("Recognizer: \(errorText)") }
            commitAndRestart(delay: quickFailure ? 1.0 : 0)
        }
    }

    private func checkRotate() {
        guard isRunning else { return }
        let age = Date().timeIntervalSince(segmentStart)
        let quiet = Date().timeIntervalSince(lastWordChange) > 0.6
        if age > segmentLength && (quiet || age > segmentLength + 15) {
            commitAndRestart(delay: 0)
        }
    }

    private func commitAndRestart(delay: TimeInterval) {
        let words = segmentWords
        segmentWords = []
        segmentID += 1              // invalidate callbacks from the old task
        sink.setRequest(nil)
        task?.cancel()
        task = nil
        request?.endAudio()
        request = nil
        onCommit?(words)
        if delay > 0 {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                self?.beginSegment()
            }
        } else {
            beginSegment()
        }
    }

    // MARK: - Non-isolated helpers (called off the main thread by the system)

    nonisolated private static func installTap(on node: AVAudioInputNode, format: AVAudioFormat, sink: BufferSink) {
        node.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in
            sink.process(buffer)
        }
    }

    nonisolated private static func makeTask(_ rec: SFSpeechRecognizer,
                                             _ req: SFSpeechAudioBufferRecognitionRequest,
                                             handler: @escaping @Sendable (String?, Bool, String?) -> Void) -> SFSpeechRecognitionTask {
        rec.recognitionTask(with: req) { result, error in
            handler(result?.bestTranscription.formattedString,
                    result?.isFinal ?? false,
                    error.map { $0.localizedDescription })
        }
    }
}
