import Foundation
import AVFoundation
import CoreAudio
import WhisperKit

enum WhisperModelChoice: String, CaseIterable, Identifiable {
    case baseEn = "base.en"
    case smallEn = "small.en"
    case largeTurbo = "large-v3-v20240930_626MB"
    case small = "small"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .baseEn: return "Base · English (fast, ~150 MB)"
        case .smallEn: return "Small · English (recommended, ~500 MB)"
        case .largeTurbo: return "Large v3 Turbo · best, Apple Silicon (~630 MB)"
        case .small: return "Small · multilingual (~500 MB)"
        }
    }
    var isEnglishOnly: Bool { self == .baseEn || self == .smallEn }
}

/// Collects input audio as 16 kHz mono floats (what Whisper expects) in a rolling buffer.
final class WhisperAudioSink: @unchecked Sendable {
    static let sampleRate: Double = 16_000
    private let lock = NSLock()
    private var samples: [Float] = []
    private let maxSamples = Int(16_000 * 30)
    private var channel: Int = -1
    private var converter: AVAudioConverter?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var lastLevel = CFAbsoluteTimeGetCurrent()
    var onLevel: (@Sendable (Float) -> Void)?

    func setChannel(_ c: Int) { lock.lock(); channel = c; lock.unlock() }

    func clear() { lock.lock(); samples.removeAll(keepingCapacity: true); lock.unlock() }

    func snapshot(lastSeconds: Double) -> [Float] {
        let n = Int(lastSeconds * Self.sampleRate)
        lock.lock(); defer { lock.unlock() }
        return Array(samples.suffix(n))
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); let ch = channel; lock.unlock()
        let mono = BufferSink.mono(buffer, channel: ch) ?? buffer

        if converter == nil || converter?.inputFormat != mono.format {
            converter = AVAudioConverter(from: mono.format, to: outFormat)
        }
        guard let converter else { return }
        let ratio = outFormat.sampleRate / mono.format.sampleRate
        let capacity = AVAudioFrameCount(Double(mono.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }

        var supplied = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return mono
        }
        guard error == nil, out.frameLength > 0, let data = out.floatChannelData?[0] else { return }
        let n = Int(out.frameLength)
        let chunk = Array(UnsafeBufferPointer(start: data, count: n))

        lock.lock()
        samples.append(contentsOf: chunk)
        if samples.count > maxSamples { samples.removeFirst(samples.count - maxSamples) }
        lock.unlock()

        let now = CFAbsoluteTimeGetCurrent()
        if now - lastLevel > 0.08 {
            lastLevel = now
            onLevel?(Self.rms(chunk))
        }
    }

    static func rms(_ x: [Float]) -> Float {
        guard !x.isEmpty else { return 0 }
        var s: Float = 0
        for v in x { s += v * v }
        return sqrt(s / Float(x.count))
    }
}

/// Stitches overlapping Whisper windows into one continuous word stream.
enum WindowMerger {
    static func merge(committed: [String], window w: [String], recent: Bool, step: Double, windowLength: Double) -> [String] {
        guard !w.isEmpty else { return [] }
        guard !committed.isEmpty, recent else { return w }
        let tail = Array(committed.suffix(8))
        // The overlap with what we already have should be in the early part of the new window.
        let limit = min(w.count, Int((Double(w.count) * 0.85).rounded(.up)) + 1)
        let a = LyricMatcher.align(tail, Array(w.prefix(limit)))
        if a.matched >= 2 { return Array(w.suffix(from: a.last + 1)) }
        // No clear overlap: keep roughly the part of the window that is new audio.
        let keep = Int((Double(w.count) * step / windowLength).rounded(.up))
        return Array(w.suffix(keep))
    }
}

/// Continuous lyric recognition using OpenAI Whisper on-device via WhisperKit.
/// Every ~second it transcribes the last few seconds of audio and appends only the new words.
@MainActor
final class WhisperListener {
    var onCommit: (([String]) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onStatus: ((String) -> Void)?

    var model: WhisperModelChoice = .smallEn
    var language: String? = "en"
    /// Lyrics to prime Whisper with (current + next slides). Empty = no prompt.
    var promptText = ""
    /// Audio below this RMS is treated as "nobody singing" and not transcribed (prevents hallucinations).
    var silenceGate: Float = 0.004

    private(set) var isRunning = false
    private(set) var inputChannels = 0

    private var whisper: WhisperKit?
    private var loadedModel: WhisperModelChoice?
    private var engine: AVAudioEngine?
    private let sink = WhisperAudioSink()
    private var loopTask: Task<Void, Never>?
    private var committedTail: [String] = []
    private var lastTranscribe = Date.distantPast
    private let windowLength: Double = 5.0
    private let step: Double = 1.0

    func setChannel(_ c: Int) { sink.setChannel(c) }

    var isModelLoaded: Bool { whisper != nil && loadedModel == model }

    func loadModelIfNeeded() async throws {
        if isModelLoaded { return }
        onStatus?("Loading Whisper \(model.rawValue)… the first time this downloads the model, which can take a few minutes.")
        whisper = nil
        let config = WhisperKitConfig(model: model.rawValue, verbose: false, prewarm: true, load: true, download: true)
        whisper = try await WhisperKit(config)
        loadedModel = model
        onStatus?("Whisper \(model.rawValue) ready")
    }

    func start(deviceID: AudioDeviceID, channel: Int) async throws {
        stop()
        try await loadModelIfNeeded()

        let engine = AVAudioEngine()
        let input = engine.inputNode
        if deviceID != 0 { try AudioDevices.setInputDevice(deviceID, on: input) }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw ListenerError.noInput }
        inputChannels = Int(format.channelCount)

        sink.clear()
        sink.setChannel(channel)
        sink.onLevel = { [weak self] level in
            Task { @MainActor in self?.onLevel?(level) }
        }
        Self.installTap(on: input, format: format, sink: sink)
        engine.prepare()
        try engine.start()
        self.engine = engine
        isRunning = true
        committedTail = []
        lastTranscribe = .distantPast
        onStatus?("Listening with Whisper \(model.rawValue)")

        loopTask = Task { @MainActor [weak self] in
            while let self, self.isRunning, !Task.isCancelled {
                let started = Date()
                await self.transcribeOnce()
                let wait = max(0.15, self.step - Date().timeIntervalSince(started))
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
    }

    func stop() {
        isRunning = false
        loopTask?.cancel()
        loopTask = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        sink.clear()
    }

    /// Forget stitching context (e.g. after a slide change), so a new window isn't merged into old words.
    func resetContext() {
        lastTranscribe = .distantPast
        committedTail = []
    }

    private func transcribeOnce() async {
        guard let whisper else { return }
        let audio = sink.snapshot(lastSeconds: windowLength)
        guard audio.count >= Int(WhisperAudioSink.sampleRate) else { return }   // need ≥ 1 s
        // Skip when the most recent audio is silent — Whisper invents text on silence.
        let recent = Array(audio.suffix(Int(WhisperAudioSink.sampleRate * 1.5)))
        guard WhisperAudioSink.rms(recent) >= silenceGate else { return }

        var options = DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: model.isEnglishOnly ? "en" : language,
            temperature: 0,
            temperatureFallbackCount: 1,
            usePrefillPrompt: true,
            detectLanguage: false,
            skipSpecialTokens: true,
            withoutTimestamps: true
        )
        options.suppressBlank = true
        options.noSpeechThreshold = 0.6
        if !promptText.isEmpty, let tokenizer = whisper.tokenizer {
            let begin = tokenizer.specialTokens.specialTokenBegin
            let tokens = tokenizer.encode(text: " " + promptText).filter { $0 < begin }
            if !tokens.isEmpty { options.promptTokens = Array(tokens.suffix(120)) }
        }

        do {
            let results = try await whisper.transcribe(audioArray: audio, decodeOptions: options)
            guard isRunning else { return }
            let text = results.map { $0.text }.joined(separator: " ")
            let words = LyricText.words(Self.stripAnnotations(text))
            let wasRecent = Date().timeIntervalSince(lastTranscribe) < windowLength
            lastTranscribe = Date()
            let new = WindowMerger.merge(committed: committedTail, window: words, recent: wasRecent,
                                         step: step, windowLength: windowLength)
            if !new.isEmpty {
                committedTail.append(contentsOf: new)
                if committedTail.count > 60 { committedTail.removeFirst(committedTail.count - 60) }
                onCommit?(new)
            }
        } catch {
            onStatus?("Whisper error: \(error.localizedDescription)")
        }
    }

    /// Remove things like "[Music]", "(singing)", "<|en|>" that Whisper sometimes emits.
    static func stripAnnotations(_ s: String) -> String {
        s.replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)|<\|[^|]*\|>|\*[^*]*\*"#, with: " ", options: .regularExpression)
    }

    nonisolated private static func installTap(on node: AVAudioInputNode, format: AVAudioFormat, sink: WhisperAudioSink) {
        node.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            sink.process(buffer)
        }
    }
}
