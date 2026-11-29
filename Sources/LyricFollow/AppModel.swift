import Foundation
import SwiftUI
import Speech
import CoreAudio
import AppKit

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
    @Published var mode: MatchMode { didSet { defaults.set(mode.rawValue, forKey: "mode.v2") } }
    @Published var confirmWords: Int { didSet { defaults.set(confirmWords, forKey: "confirmWords") } }
    @Published var jumpAnywhere: Bool { didSet { defaults.set(jumpAnywhere, forKey: "jumpAnywhere") } }
    @Published var vocalFilter: Bool { didSet { defaults.set(vocalFilter, forKey: "vocalFilter"); whisper.vocalFilter = vocalFilter } }
    @Published var threshold: Double { didSet { defaults.set(threshold, forKey: "threshold") } }
    @Published var leadWords: Int { didSet { defaults.set(leadWords, forKey: "leadWords") } }
    @Published var lookahead: Int { didSet { defaults.set(lookahead, forKey: "lookahead") } }
    @Published var localeID: String { didSet { defaults.set(localeID, forKey: "localeID") } }
    @Published var deviceID: AudioDeviceID { didSet { defaults.set(Int(deviceID), forKey: "deviceID") } }
    @Published var channel: Int { didSet { defaults.set(channel, forKey: "channel"); listener.setChannel(channel); whisper.setChannel(channel) } }
    @Published var preferOnDevice: Bool { didSet { defaults.set(preferOnDevice, forKey: "preferOnDevice") } }
    @Published var engine: RecognitionEngine { didSet { defaults.set(engine.rawValue, forKey: "engine") } }
    @Published var whisperModel: WhisperModelChoice { didSet { defaults.set(whisperModel.rawValue, forKey: "whisperModel.v2") } }
    @Published var primeWithLyrics: Bool { didSet { defaults.set(primeWithLyrics, forKey: "primeWithLyrics.v2"); updateWhisperPrompt() } }
    @Published var learnEnabled: Bool { didSet { defaults.set(learnEnabled, forKey: "learnEnabled") } }
    @Published var learnedFacts = 0
    @Published var autoStartNextSong: Bool { didSet { defaults.set(autoStartNextSong, forKey: "autoStartNextSong") } }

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
    @Published var aiLatency: Double?
    @Published var playlist: PPPlaylistState?
    @Published var nextSong: PPPlaylistItem?
    @Published var nextPresentation: PPPresentation?
    @Published var nextSongScore: Double?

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
    private var lastPlaylistLoad = Date.distantPast
    private var lastNextLoad = Date.distantPast
    private var failCount = 0
    private let learning = LearningStore()
    private var lastAuto: (from: Int, to: Int, time: Date, uuid: String)?
    private let cooldown: TimeInterval = 0.8

    init() {
        let d = UserDefaults.standard
        host = d.string(forKey: "host") ?? "127.0.0.1"
        port = d.object(forKey: "port") as? Int ?? 1025
        autoAdvance = d.object(forKey: "autoAdvance") as? Bool ?? true
        mode = MatchMode(rawValue: d.string(forKey: "mode.v2") ?? "") ?? .follow
        confirmWords = d.object(forKey: "confirmWords") as? Int ?? 3
        jumpAnywhere = d.object(forKey: "jumpAnywhere") as? Bool ?? true
        vocalFilter = d.object(forKey: "vocalFilter") as? Bool ?? true
        threshold = d.object(forKey: "threshold") as? Double ?? 0.6
        leadWords = d.object(forKey: "leadWords") as? Int ?? 3
        lookahead = d.object(forKey: "lookahead") as? Int ?? 3
        localeID = d.string(forKey: "localeID") ?? "en-US"
        deviceID = AudioDeviceID(d.object(forKey: "deviceID") as? Int ?? 0)
        channel = d.object(forKey: "channel") as? Int ?? -1
        preferOnDevice = d.object(forKey: "preferOnDevice") as? Bool ?? true
        engine = RecognitionEngine(rawValue: d.string(forKey: "engine") ?? "") ?? .whisper
        whisperModel = WhisperModelChoice(rawValue: d.string(forKey: "whisperModel.v2") ?? "") ?? .largeTurbo
        primeWithLyrics = d.object(forKey: "primeWithLyrics.v2") as? Bool ?? true
        autoStartNextSong = d.object(forKey: "autoStartNextSong") as? Bool ?? true
        learnEnabled = d.object(forKey: "learnEnabled") as? Bool ?? true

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
        whisper.vocalFilter = vocalFilter
        whisper.onLatency = { [weak self] t in self?.aiLatency = t }
        whisper.onCommit = { [weak self] words in self?.commit(words) }
        whisper.onLevel = { [weak self] l in self?.level = l }
        whisper.onStatus = { [weak self] s in
            self?.listenStatus = s
            self?.addLog(s)
        }
    }

    var settings: MatchSettings {
        MatchSettings(mode: mode, threshold: threshold, leadWords: leadWords, lookahead: lookahead,
                      confirmWords: confirmWords, jumpAnywhere: jumpAnywhere)
    }

    // MARK: - ProPresenter connection

    func connect() {
        pollTask?.cancel()
        let c = ProPresenterClient(host: host, port: port)
        client = c
        connectionStatus = "Connecting…"
        presentation = nil
        currentIndex = -1
        playlist = nil
        nextSong = nil
        nextPresentation = nil
        failCount = 0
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
            let songChanged = p?.uuid != presentation?.uuid
            let contentChanged = p != presentation
            if contentChanged { presentation = p }
            if let p, contentChanged {
                if songChanged {
                    learnedFacts = learning.memory(for: p).factCount
                    let arr = p.arrangementName.map { " (\($0) arrangement)" } ?? ""
                    addLog("Loaded \"\(p.name)\"\(arr) — \(p.slides.count) slides")
                } else {
                    addLog("Slides updated in \"\(p.name)\" — \(p.slides.count) slides")
                }
                updateContextualStrings()
            }
            if songChanged {
                resetFresh()
                await loadPlaylist()
            }
        } catch {
            addLog("Couldn't load active presentation: \(error.localizedDescription)")
        }
    }

    /// Reload slides now (also bound to ⌘R and the Reload button).
    func reloadAll() {
        Task {
            await loadPresentation()
            lastNextLoad = .distantPast
            await loadPlaylist()
        }
    }

    /// Read the active playlist and preload the lyrics of the next song.
    func loadPlaylist() async {
        guard let client else { return }
        lastPlaylistLoad = Date()
        let state = try? await client.playlistState()
        if state != playlist { playlist = state }
        let next = state?.nextSong
        if next != nextSong {
            nextSong = next
            nextPresentation = nil
            nextSongScore = nil
            lastNextLoad = .distantPast
        }
        guard let next, let uuid = next.presentationUUID, !uuid.isEmpty,
              Date().timeIntervalSince(lastNextLoad) > 10 else { return }
        lastNextLoad = Date()
        if let np = try? await client.presentation(uuid: uuid, arrangementUUID: next.arrangementUUID),
           np != nextPresentation {
            if nextPresentation == nil { addLog("Up next: \"\(np.name)\" — lyrics preloaded") }
            nextPresentation = np
            updateContextualStrings()
        }
    }

    private func pollOnce() async {
        guard let client else { return }
        do {
            let liveSlide = try await client.currentSlideIndex()
            failCount = 0
            if !isConnected {
                isConnected = true
                connectionStatus = "Connected"
                addLog("Connected")
            }
            guard let liveSlide else { return }
            if presentation == nil || (!liveSlide.uuid.isEmpty && liveSlide.uuid != presentation?.uuid) {
                await loadPresentation()
            } else if Date().timeIntervalSince(lastPresentationLoad) > 3 {
                await loadPresentation()   // picks up slide edits made in ProPresenter
            }
            if Date().timeIntervalSince(lastPlaylistLoad) > 3 {
                await loadPlaylist()
            }
            if liveSlide.index != currentIndex && Date().timeIntervalSince(lastTriggerTime) > 1.5 {
                noteLeaving(from: currentIndex, to: liveSlide.index, manual: true)
                currentIndex = liveSlide.index
                resetFresh()
            }
        } catch {
            // Ride out the odd slow reply; only report a drop after 3 failures in a row.
            failCount += 1
            if failCount >= 3 {
                if isConnected { addLog("Lost connection: \(error.localizedDescription)") }
                isConnected = false
                connectionStatus = "Can't reach ProPresenter: \(error.localizedDescription)"
            }
        }
    }

    func copyDebugInfo() {
        guard let client else {
            addLog("Connect to ProPresenter first, then copy debug info.")
            return
        }
        Task {
            let dump = await client.debugDump()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(dump, forType: .string)
            addLog("Debug info copied to the clipboard (\(dump.count) characters).")
        }
    }

    private func updateContextualStrings() {
        // Bias the recognizer toward this song's lines and the start of the next song.
        var seen = Set<String>()
        var phrases: [String] = []
        func add(_ slides: [PPSlide]) {
            for s in slides where s.enabled {
                for line in s.text.split(whereSeparator: \.isNewline) {
                    let t = line.trimmingCharacters(in: .whitespaces)
                    if !t.isEmpty, seen.insert(t.lowercased()).inserted { phrases.append(t) }
                }
            }
        }
        if let p = presentation { add(p.slides) }
        if let np = nextPresentation { add(Array(np.slides.prefix(3))) }
        let newStrings = Array(phrases.prefix(100))
        if newStrings != listener.contextualStrings {
            listener.contextualStrings = newStrings
            listener.restartSegment()
        }
    }

    // MARK: - Triggering

    func trigger(_ index: Int, reason: String, auto: Bool = false) {
        guard let client, let p = presentation, index >= 0, index < p.slides.count else { return }
        var target = index
        while target < p.slides.count - 1 && !p.slides[target].enabled { target += 1 }  // skip disabled
        noteLeaving(from: currentIndex, to: target, manual: !auto)
        lastAuto = auto ? (currentIndex, target, Date(), p.uuid) : nil
        lastTriggerTime = Date()
        currentIndex = target
        resetFresh()
        addLog("→ Slide \(target + 1): \(reason)")
        Task {
            do { try await client.trigger(index: target) }
            catch { addLog("Trigger failed: \(error.localizedDescription)") }
        }
    }

    /// Start the next song in the playlist at the given slide.
    func startNextSong(cue: Int, reason: String) {
        guard let client, let next = nextSong else { return }
        noteLeaving(from: currentIndex, to: -1, manual: false)
        lastAuto = nil
        lastTriggerTime = Date()
        addLog("→ Next song \"\(next.name)\", slide \(cue + 1): \(reason)")
        if let np = nextPresentation {
            presentation = np
            currentIndex = cue
        }
        nextSong = nil
        nextPresentation = nil
        nextSongScore = nil
        lastPresentationLoad = .distantPast
        lastPlaylistLoad = .distantPast
        resetFresh()
        updateContextualStrings()
        Task {
            do { try await client.triggerPlaylistItem(index: next.index, cue: cue) }
            catch { addLog("Couldn't start next song: \(error.localizedDescription)") }
        }
    }

    func next() {
        if let p = presentation, currentIndex >= p.slides.count - 1, nextSong != nil {
            startNextSong(cue: 0, reason: "manual next")
        } else {
            trigger(currentIndex + 1, reason: "manual next")
        }
    }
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
        guard primeWithLyrics, let p = presentation else {
            whisper.promptText = ""
            return
        }
        // Song title + the lyrics about to be sung. On the last slide, include the next song too.
        let start = max(currentIndex, 0)
        var parts = ["\(p.name)."]
        parts += p.slides.dropFirst(start).filter { $0.enabled && !$0.words.isEmpty }.prefix(3).map { $0.text }
        if let np = nextPresentation, isOnFinalLyricSlide(p) {
            parts.append("\(np.name).")
            parts += np.slides.filter { $0.enabled && !$0.words.isEmpty }.prefix(2).map { $0.text }
        }
        whisper.promptText = parts.joined(separator: " ").replacingOccurrences(of: "\n", with: " ")
    }

    private func evaluate() {
        let all = committedTail + live
        transcript = all.suffix(40).joined(separator: " ")
        let fresh = freshWords()
        freshTranscript = fresh.suffix(20).joined(separator: " ")

        guard let p = presentation else { decisionText = "No active presentation"; return }
        let slideWords = p.slides.map { $0.enabled ? $0.words : [] }
        let hints = learnEnabled ? learning.hints(for: p, current: currentIndex) : SongHints()
        let d = LyricMatcher.evaluate(slides: slideWords, current: currentIndex, fresh: fresh,
                                      settings: settings, hints: hints)
        scores = d.scores
        decisionText = d.reason

        // Near the end of the song, listen for the start of the next song in the playlist.
        nextSongScore = nil
        if d.target == nil, let np = nextPresentation, isOnFinalLyricSlide(p) {
            let slides = np.slides.filter { $0.enabled && !$0.words.isEmpty }.prefix(3)
            var best: (cue: Int, score: Double)? = nil
            for s in slides {
                let m = LyricMatcher.measure(tail: Array(fresh.suffix(settings.tailSize)), slide: s.words)
                guard m.run >= min(confirmWords + 1, s.words.count) else { continue }
                if best == nil || m.score > best!.score { best = (s.id, m.score) }
            }
            nextSongScore = best?.score
            let needed = min(0.95, threshold + 0.15)   // stricter: changing songs is a big jump
            if autoAdvance, autoStartNextSong, let best, fresh.count >= 4, best.score >= needed,
               Date().timeIntervalSince(lastTriggerTime) > cooldown {
                startNextSong(cue: best.cue, reason: "hearing next song (\(Int(best.score * 100))% match)")
                return
            }
        }

        guard autoAdvance, let target = d.target, target != currentIndex,
              Date().timeIntervalSince(lastTriggerTime) > cooldown else { return }
        trigger(target, reason: d.reason, auto: true)
    }

    // MARK: - Learning

    /// Called whenever the live slide changes: learn repeats, corrections and out-of-order jumps.
    private func noteLeaving(from: Int, to: Int, manual: Bool) {
        guard learnEnabled, let p = presentation, from >= 0, from < p.slides.count else { return }
        let slide = p.slides[from]
        let fromKey = LearningStore.slideKey(slide)
        guard !fromKey.isEmpty else { return }
        var learned: [String] = []

        // 1. Repeats: they sang well over this slide's worth of its own words before moving on.
        let fresh = freshWords()
        let n = slide.words.count
        if n >= 3, Double(fresh.count) >= Double(n) * 1.7 {
            // Sung through once, then (most of) it again before the next slide started.
            let firstPass = Array(fresh.prefix(n))
            let secondPass = Array(fresh.dropFirst(n).dropLast(min(confirmWords, max(0, fresh.count - n))))
            let once = LyricMatcher.score(tail: firstPass, slide: slide.words)
            let again = LyricMatcher.score(tail: secondPass, slide: slide.words)
            if once >= 0.6, again >= 0.6, Double(secondPass.count) >= Double(n) * 0.6 {
                learning.update(p) { $0.repeats[fromKey, default: 0] += 1 }
                learned.append("the team repeats \"\(Self.preview(slide))\"")
            }
        }

        if manual {
            // 2. Corrections: the operator undid an automatic change within a few seconds.
            if let a = lastAuto, a.uuid == p.uuid, Date().timeIntervalSince(a.time) < 6, a.to == from,
               a.from >= 0, a.from < p.slides.count, to != a.to {
                let undoneKey = LearningStore.slideKey(p.slides[a.from])
                learning.update(p) { $0.corrections[undoneKey, default: 0] += 1 }
                learned.append("wait longer before leaving \"\(Self.preview(p.slides[a.from]))\"")
            }
            // 3. Out-of-order jumps the operator made (e.g. back to the chorus).
            if to >= 0, to < p.slides.count, to != from, to != from + 1, !p.slides[to].words.isEmpty {
                let toKey = LearningStore.slideKey(p.slides[to])
                learning.update(p) { $0.jumps[fromKey, default: [:]][toKey, default: 0] += 1 }
                learned.append("from \"\(Self.preview(slide))\" the team may go to \"\(Self.preview(p.slides[to]))\"")
            }
        }
        lastAuto = nil
        if !learned.isEmpty {
            learnedFacts = learning.memory(for: p).factCount
            for l in learned { addLog("Learned: \(l)") }
        }
    }

    func forgetThisSong() {
        guard let p = presentation else { return }
        learning.forget(p)
        learnedFacts = 0
        addLog("Forgot learned habits for \"\(p.name)\"")
    }

    func forgetAllLearning() {
        learning.forgetAll()
        learnedFacts = 0
        addLog("Forgot all learned habits")
    }

    private static func preview(_ s: PPSlide) -> String {
        let w = s.words.prefix(5).joined(separator: " ")
        return s.words.count > 5 ? w + "…" : w
    }

    /// True when no lyric slides remain after the live one.
    private func isOnFinalLyricSlide(_ p: PPPresentation) -> Bool {
        guard let lastLyric = p.slides.lastIndex(where: { $0.enabled && !$0.words.isEmpty }) else { return true }
        return currentIndex >= lastLyric
    }

    private func addLog(_ s: String) {
        log.append(LogEntry(text: s))
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }
}
