import Foundation
import SwiftUI
import Speech
import CoreAudio

struct LogEntry: Identifiable {
    let id = UUID()
    let time = Date()
    let text: String
}

enum RecognitionEngine: String, CaseIterable, Identifiable {
    case whisper
    case apple
    var id: String { rawValue }
    var label: String {
        switch self {
        case .whisper: return "Whisper AI (best for singing)"
        case .apple: return "Apple Speech (lighter, faster)"
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    // MARK: Settings (persisted)
    @Published var host: String { didSet { defaults.set(host, forKey: "host") } }
    @Published var port: Int { didSet { defaults.set(port, forKey: "port") } }
    @Published var autoAdvance: Bool { didSet { defaults.set(autoAdvance, forKey: "autoAdvance"); if autoAdvance { resetFresh() } } }
    @Published var mode: MatchMode { didSet { defaults.set(mode.rawValue, forKey: "mode") } }
    @Published var threshold: Double { didSet { defaults.set(threshold, forKey: "threshold") } }
    @Published var leadWords: Int { didSet { defaults.set(leadWords, forKey: "leadWords") } }
    @Published var lookahead: Int { didSet { defaults.set(lookahead, forKey: "lookahead") } }
    @Published var localeID: String { didSet { defaults.set(localeID, forKey: "localeID") } }
    @Published var deviceID: AudioDeviceID { didSet { defaults.set(Int(deviceID), forKey: "deviceID") } }
    @Published var channel: Int { didSet { defaults.set(channel, forKey: "channel"); listener.setChannel(channel); whisper.setChannel(channel) } }
    @Published var preferOnDevice: Bool { didSet { defaults.set(preferOnDevice, forKey: "preferOnDevice") } }
    @Published var engine: RecognitionEngine { didSet { defaults.set(engine.rawValue, forKey: "engine") } }
    @Published var whisperModel: WhisperModelChoice { didSet { defaults.set(whisperModel.rawValue, forKey: "whisperModel") } }
    @Published var primeWithLyrics: Bool { didSet { defaults.set(primeWithLyrics, forKey: "primeWithLyrics"); updateWhisperPrompt() } }

    // MARK: Live state
    @Published var isConnected = false
    @Published var connectionStatus = "Not connected"
    @Published var presentation: PPPresentation?
    @Published var currentIndex: Int = -1
    @Published var isListening = false
    @Published var isStarting = false
    @Published var listenStatus = "Stopped"
    @Published var level: Float = 0
    @Published var transcript = ""
    @Published var freshTranscript = ""
    @Published var scores: [Int: Double] = [:]
    @Published var decisionText = ""
    @Published var log: [LogEntry] = []
    @Published var devices: [AudioInputDevice] = []
    @Published var inputChannels = 0

    let locales: [Locale]

    private let defaults = UserDefaults.standard
    private var client: ProPresenterClient?
    private let listener: SpeechListener
    private let whisper: WhisperListener
    private var pollTask: Task<Void, Never>?

    // Word stream bookkeeping
    private var committedTail: [String] = []
    private var committedTotal = 0
    private var live: [String] = []
    private var advanceMark = 0
    private var lastTriggerTime = Date.distantPast
    private var lastPresentationLoad = Date.distantPast
    private let cooldown: TimeInterval = 0.8

    init() {
        let d = UserDefaults.standard
        host = d.string(forKey: "host") ?? "127.0.0.1"
        port = d.object(forKey: "port") as? Int ?? 1025
        autoAdvance = d.object(forKey: "autoAdvance") as? Bool ?? true
        mode = MatchMode(rawValue: d.string(forKey: "mode") ?? "") ?? .lead
        threshold = d.object(forKey: "threshold") as? Double ?? 0.6
        leadWords = d.object(forKey: "leadWords") as? Int ?? 3
        lookahead = d.object(forKey: "lookahead") as? Int ?? 3
        localeID = d.string(forKey: "localeID") ?? "en-US"
        deviceID = AudioDeviceID(d.object(forKey: "deviceID") as? Int ?? 0)
        channel = d.object(forKey: "channel") as? Int ?? -1
        preferOnDevice = d.object(forKey: "preferOnDevice") as? Bool ?? true
        engine = RecognitionEngine(rawValue: d.string(forKey: "engine") ?? "") ?? .whisper
        whisperModel = WhisperModelChoice(rawValue: d.string(forKey: "whisperModel") ?? "") ?? .smallEn
        primeWithLyrics = d.object(forKey: "primeWithLyrics") as? Bool ?? false

        locales = SFSpeechRecognizer.supportedLocales().sorted { $0.identifier < $1.identifier }
        listener = SpeechListener()
        whisper = WhisperListener()
        refreshDevices()

        listener.onWords = { [weak self] words in self?.liveWordsChanged(words) }
        listener.onCommit = { [weak self] words in self?.commit(words) }
        listener.onLevel = { [weak self] l in self?.level = l }
        listener.onStatus = { [weak self] s in
            self?.listenStatus = s
            self?.addLog(s)
        }
        whisper.onCommit = { [weak self] words in self?.commit(words) }
        whisper.onLevel = { [weak self] l in self?.level = l }
        whisper.onStatus = { [weak self] s in
            self?.listenStatus = s
            self?.addLog(s)
        }
    }

    var settings: MatchSettings {
        MatchSettings(mode: mode, threshold: threshold, leadWords: leadWords, lookahead: lookahead)
    }

    // MARK: - ProPresenter connection

    func connect() {
        pollTask?.cancel()
        let c = ProPresenterClient(host: host, port: port)
        client = c
        connectionStatus = "Connecting…"
        presentation = nil
        currentIndex = -1
        Task {
            do {
                let v = try await c.version()
                isConnected = true
                connectionStatus = "Connected to \(v)"
                addLog("Connected to \(v) at \(host):\(port)")
                await loadPresentation()
            } catch {
                isConnected = false
                connectionStatus = "Can't reach ProPresenter: \(error.localizedDescription)"
                addLog(connectionStatus)
            }
        }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollOnce()
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
    }

    func disconnect() {
        pollTask?.cancel()
        pollTask = nil
        client = nil
        isConnected = false
        connectionStatus = "Not connected"
    }

    func loadPresentation() async {
        guard let client else { return }
        lastPresentationLoad = Date()
        do {
            let p = try await client.activePresentation()
            let changed = p?.uuid != presentation?.uuid
            presentation = p
            if let p {
                if changed { addLog("Loaded \"\(p.name)\" — \(p.slides.count) slides") }
                updateContextualStrings(p)
            }
            if changed { resetFresh() }
        } catch {
            addLog("Couldn't load active presentation: \(error.localizedDescription)")
        }
    }

    private func pollOnce() async {
        guard let client else { return }
        do {
            let liveSlide = try await client.currentSlideIndex()
            if !isConnected {
                isConnected = true
                connectionStatus = "Connected"
            }
            guard let liveSlide else { return }
            if presentation == nil || (!liveSlide.uuid.isEmpty && liveSlide.uuid != presentation?.uuid) {
                await loadPresentation()
            } else if Date().timeIntervalSince(lastPresentationLoad) > 15 {
                await loadPresentation()   // pick up edits to slide text
            }
            if liveSlide.index != currentIndex && Date().timeIntervalSince(lastTriggerTime) > 1.5 {
                currentIndex = liveSlide.index
                resetFresh()
            }
        } catch {
            if isConnected { addLog("Lost connection: \(error.localizedDescription)") }
            isConnected = false
            connectionStatus = "Can't reach ProPresenter: \(error.localizedDescription)"
        }
    }

    private func updateContextualStrings(_ p: PPPresentation) {
        // Bias the recognizer toward this song's lines.
        var seen = Set<String>()
        var phrases: [String] = []
        for s in p.slides where s.enabled {
            for line in s.text.split(whereSeparator: \.isNewline) {
                let t = line.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty, seen.insert(t.lowercased()).inserted { phrases.append(t) }
            }
        }
        let newStrings = Array(phrases.prefix(100))
        if newStrings != listener.contextualStrings {
            listener.contextualStrings = newStrings
            listener.restartSegment()
        }
    }

    // MARK: - Triggering

    func trigger(_ index: Int, reason: String) {
        guard let client, let p = presentation, index >= 0, index < p.slides.count else { return }
        var target = index
        while target < p.slides.count - 1 && !p.slides[target].enabled { target += 1 }  // skip disabled
        lastTriggerTime = Date()
        currentIndex = target
        resetFresh()
        addLog("→ Slide \(target + 1): \(reason)")
        Task {
            do { try await client.trigger(index: target) }
            catch { addLog("Trigger failed: \(error.localizedDescription)") }
        }
    }

    func next() { trigger(currentIndex + 1, reason: "manual next") }
    func previous() { trigger(max(0, currentIndex - 1), reason: "manual previous") }

    // MARK: - Listening

    func refreshDevices() {
        devices = AudioDevices.inputDevices()
        if !devices.contains(where: { $0.id == deviceID }) { deviceID = 0 }
    }

    func toggleListening() {
        if isListening { stopListening() } else { startListening() }
    }

    func startListening() {
        guard !isStarting else { return }
        isStarting = true
        Task {
            defer { isStarting = false }
            let problem: String?
            if engine == .apple {
                problem = await SpeechListener.requestPermissions()
            } else {
                problem = await SpeechListener.requestMicrophonePermission()
            }
            if let problem {
                listenStatus = problem
                addLog(problem)
                return
            }
            do {
                switch engine {
                case .apple:
                    listener.preferOnDevice = preferOnDevice
                    try listener.start(localeID: localeID, deviceID: deviceID, channel: channel)
                    inputChannels = listener.inputChannels
                case .whisper:
                    whisper.model = whisperModel
                    whisper.language = String(localeID.prefix(2))
                    updateWhisperPrompt()
                    try await whisper.start(deviceID: deviceID, channel: channel)
                    inputChannels = whisper.inputChannels
                }
                if channel >= inputChannels { channel = -1 }
                isListening = true
                resetFresh()
            } catch {
                listenStatus = error.localizedDescription
                addLog("Couldn't start listening: \(error.localizedDescription)")
            }
        }
    }

    func stopListening() {
        listener.stop()
        whisper.stop()
        isListening = false
        level = 0
        listenStatus = "Stopped"
    }

    /// Type or paste lyrics to simulate singing (for rehearsal / testing without a mic).
    func simulate(_ text: String) {
        for w in LyricText.words(text) {
            commit([w])
        }
    }

    // MARK: - Word stream

    private func liveWordsChanged(_ words: [String]) {
        live = words
        evaluate()
    }

    private func commit(_ words: [String]) {
        committedTail.append(contentsOf: words)
        committedTotal += words.count
        if committedTail.count > 300 { committedTail.removeFirst(committedTail.count - 300) }
        live = []
        evaluate()
    }

    private var totalWords: Int { committedTotal + live.count }

    private func freshWords() -> [String] {
        let all = committedTail + live
        let n = max(0, min(totalWords - advanceMark, all.count))
        return Array(all.suffix(n))
    }

    func resetFresh() {
        advanceMark = totalWords
        freshTranscript = ""
        updateWhisperPrompt()
    }

    /// Optionally prime Whisper with the lyrics it's about to hear (current + next slide).
    private func updateWhisperPrompt() {
        guard primeWithLyrics, let p = presentation, currentIndex >= 0 else {
            whisper.promptText = ""
            return
        }
        let upcoming = p.slides.dropFirst(currentIndex).prefix(2).filter { $0.enabled }.map { $0.text }
        whisper.promptText = upcoming.joined(separator: " ").replacingOccurrences(of: "\n", with: " ")
    }

    private func evaluate() {
        let all = committedTail + live
        transcript = all.suffix(40).joined(separator: " ")
        let fresh = freshWords()
        freshTranscript = fresh.suffix(20).joined(separator: " ")

        guard let p = presentation else { decisionText = "No active presentation"; return }
        let slideWords = p.slides.map { $0.enabled ? $0.words : [] }
        let d = LyricMatcher.evaluate(slides: slideWords, current: currentIndex, fresh: fresh, settings: settings)
        scores = d.scores
        decisionText = d.reason

        guard autoAdvance, let target = d.target, target != currentIndex,
              Date().timeIntervalSince(lastTriggerTime) > cooldown else { return }
        trigger(target, reason: d.reason)
    }

    private func addLog(_ s: String) {
        log.append(LogEntry(text: s))
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }
}
