import SwiftUI
import AppKit

@main
struct LyricFollowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var model = AppModel()
    @StateObject private var updater = Updater()

    var body: some Scene {
        WindowGroup("LyricFollow") {
            ContentView()
                .environmentObject(model)
                .environmentObject(updater)
                .frame(minWidth: 980, minHeight: 640)
                .task { await updater.check(silent: true) }
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Task { await updater.check(silent: false) } }
            }
            CommandMenu("Control") {
                Button(model.isListening ? "Stop Listening" : "Start Listening") { model.toggleListening() }
                    .keyboardShortcut("l", modifiers: .command)
                Button(model.autoAdvance ? "Pause Auto-Advance" : "Resume Auto-Advance") { model.autoAdvance.toggle() }
                    .keyboardShortcut("a", modifiers: [.command, .shift])
                Divider()
                Button("Next Slide") { model.next() }
                    .keyboardShortcut(.rightArrow, modifiers: .command)
                Button("Previous Slide") { model.previous() }
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                Button("Reload Slides") { model.reloadAll() }
                    .keyboardShortcut("r", modifiers: .command)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (e.g. `swift run`).
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

// MARK: - Main window

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            SettingsPanel()
                .frame(width: 330)
            Divider()
            VStack(spacing: 0) {
                UpdateBanner()
                StatusBar()
                Divider()
                SlideList()
                Divider()
                TranscriptPanel()
                    .frame(height: 190)
            }
        }
    }
}

struct StatusBar: View {
    @EnvironmentObject var model: AppModel

    private var subtitle: String {
        guard let p = model.presentation else { return "Click a slide of the song in ProPresenter to make it active." }
        var parts = ["Slide \(model.currentIndex + 1) of \(p.slides.count)"]
        if let a = p.arrangementName { parts.append(a) }
        if let next = model.nextSong { parts.append("Up next: \(next.name)") }
        parts.append(model.decisionText)
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.presentation?.name ?? "No active presentation")
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button { model.previous() } label: { Image(systemName: "chevron.left") }
                .help("Previous slide (⌘←)")
            Button { model.next() } label: { Image(systemName: "chevron.right") }
                .help("Next slide (⌘→)")
            Toggle(isOn: $model.autoAdvance) {
                Text(model.autoAdvance ? "AUTO" : "PAUSED").font(.headline.monospaced())
            }
            .toggleStyle(.button)
            .tint(model.autoAdvance ? .green : .orange)
            .help("Pause/resume automatic slide changes (⇧⌘A)")
            Button {
                model.toggleListening()
            } label: {
                if model.isStarting {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Loading AI…") }
                } else {
                    Label(model.isListening ? "Stop" : "Listen",
                          systemImage: model.isListening ? "stop.circle.fill" : "mic.circle.fill")
                }
            }
            .disabled(model.isStarting)
            .buttonStyle(.borderedProminent)
            .tint(model.isListening ? .red : .accentColor)
            .help("Start/stop listening (⌘L)")
        }
        .padding(12)
    }
}

struct SlideList: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollViewReader { proxy in
            List {
                if let p = model.presentation {
                    ForEach(p.slides) { slide in
                        SlideRow(slide: slide,
                                 isCurrent: slide.id == model.currentIndex,
                                 score: model.scores[slide.id])
                            .id(slide.id)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { model.trigger(slide.id, reason: "double-clicked") }
                    }
                    if let next = model.nextSong {
                        Section {
                            if let np = model.nextPresentation {
                                ForEach(np.slides.filter { $0.enabled && !$0.words.isEmpty }.prefix(3)) { slide in
                                    SlideRow(slide: slide, isCurrent: false, score: nil)
                                        .opacity(0.75)
                                        .contentShape(Rectangle())
                                        .onTapGesture(count: 2) { model.startNextSong(cue: slide.id, reason: "double-clicked") }
                                }
                            } else {
                                Text(next.presentationUUID == nil
                                     ? "This ProPresenter version doesn't share the next song's lyrics, so it will be loaded when it goes live."
                                     : "Loading lyrics…")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } header: {
                            HStack {
                                Text("UP NEXT IN \(model.playlist?.playlistName.uppercased() ?? "PLAYLIST"): \(next.name)")
                                    .font(.caption.weight(.bold))
                                Spacer()
                                if let sc = model.nextSongScore {
                                    Text("\(Int(sc * 100))% match").font(.caption2.monospacedDigit())
                                }
                            }
                        }
                    }
                } else {
                    Text("Waiting for ProPresenter… Connect on the left, then click the first slide of a song in ProPresenter.")
                        .foregroundStyle(.secondary)
                        .padding()
                }
            }
            .listStyle(.inset)
            .onChange(of: model.currentIndex) { idx in
                withAnimation { proxy.scrollTo(idx, anchor: .center) }
            }
        }
    }
}

struct SlideRow: View {
    let slide: PPSlide
    let isCurrent: Bool
    let score: Double?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(slide.id + 1)")
                .font(.caption.monospacedDigit())
                .frame(width: 26, alignment: .trailing)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                if !slide.groupName.isEmpty {
                    Text(slide.groupName.uppercased())
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                }
                Text(slide.text.isEmpty ? "(blank)" : slide.text)
                    .font(.body)
                    .foregroundStyle(slide.enabled ? .primary : .tertiary)
                    .strikethrough(!slide.enabled)
            }
            Spacer()
            if let score {
                VStack(alignment: .trailing, spacing: 2) {
                    ProgressView(value: min(max(score, 0), 1))
                        .frame(width: 70)
                    Text("\(Int(score * 100))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isCurrent ? Color.accentColor.opacity(0.25) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isCurrent ? Color.accentColor : Color.clear, lineWidth: 2)
        )
    }
}

struct TranscriptPanel: View {
    @EnvironmentObject var model: AppModel
    @State private var testText = ""

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Hearing").font(.headline)
                    LevelMeter(level: model.level)
                    if let t = model.aiLatency, model.isListening, model.engine == .whisper {
                        Text("AI \(String(format: "%.1f", t)) s")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(t > 1.6 ? .orange : .secondary)
                            .help("How long the AI takes to process each moment of audio")
                    }
                    Spacer()
                    Text(model.listenStatus).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(model.freshTranscript.isEmpty ? "…" : model.freshTranscript)
                            .font(.title3)
                        Text(model.transcript)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                HStack {
                    TextField("Rehearse without a mic: type or paste lyrics and press Return", text: $testText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { model.simulate(testText); testText = "" }
                    Button("Send") { model.simulate(testText); testText = "" }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity)
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Text("Log").font(.headline)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(model.log) { e in
                                Text("\(e.time.formatted(date: .omitted, time: .standard))  \(e.text)")
                                    .font(.caption.monospaced())
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(e.id)
                            }
                        }
                    }
                    .onChange(of: model.log.count) { _ in
                        if let last = model.log.last { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
            .padding(10)
            .frame(width: 300)
        }
    }
}

struct LevelMeter: View {
    let level: Float
    var body: some View {
        // Map RMS (~0.0–0.3) onto a dB-ish 0–1 scale.
        let db = 20 * log10(max(Double(level), 0.000_01))
        let v = min(max((db + 60) / 60, 0), 1)
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule().fill(v > 0.85 ? Color.red : Color.green)
                    .frame(width: geo.size.width * v)
            }
        }
        .frame(width: 120, height: 8)
    }
}

// MARK: - Settings

struct SettingsPanel: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var updater: Updater

    var body: some View {
        Form {
            Section("ProPresenter") {
                TextField("Host / IP", text: $model.host)
                TextField("Port", value: $model.port, format: .number.grouping(.never))
                HStack {
                    Circle().fill(model.isConnected ? Color.green : Color.red).frame(width: 9, height: 9)
                    Text(model.connectionStatus).font(.caption).lineLimit(2)
                }
                HStack {
                    Button(model.isConnected ? "Reconnect" : "Connect") { model.connect() }
                    if model.isConnected { Button("Disconnect") { model.disconnect() } }
                }
                HStack {
                    Button("Reload Slides") { model.reloadAll() }
                        .help("Slides also refresh automatically every few seconds (⌘R)")
                    Button("Copy Debug Info") { model.copyDebugInfo() }
                        .help("Copies what ProPresenter is reporting, to paste when asking for help")
                }
                if let pl = model.playlist {
                    Text("Playlist: \(pl.playlistName)" + (model.nextSong.map { " · next: \($0.name)" } ?? " · last song"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("AI recognition") {
                Picker("Engine", selection: $model.engine) {
                    ForEach(RecognitionEngine.allCases) { e in Text(e.label).tag(e) }
                }
                if model.engine == .whisper {
                    Picker("Model", selection: $model.whisperModel) {
                        ForEach(WhisperModelChoice.allCases) { m in Text(m.label).tag(m) }
                    }
                    Toggle("Hint the AI with the song title and upcoming lyrics", isOn: $model.primeWithLyrics)
                    Toggle("Vocal focus filter (cuts bass and kick drum)", isOn: $model.vocalFilter)
                    Text("Runs OpenAI's Whisper model on this Mac. The model downloads once (internet needed the first time). After that it works offline.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Toggle("Prefer on-device recognition", isOn: $model.preferOnDevice)
                }
            }

            Section("Audio input") {
                Picker("Device", selection: $model.deviceID) {
                    ForEach(model.devices) { d in Text(d.name).tag(d.id) }
                }
                Picker("Channel", selection: $model.channel) {
                    Text("Mix all channels").tag(-1)
                    ForEach(0..<max(model.inputChannels, 0), id: \.self) { c in
                        Text("Channel \(c + 1)").tag(c)
                    }
                }
                .disabled(model.inputChannels <= 1)
                Picker("Language", selection: $model.localeID) {
                    ForEach(model.locales, id: \.identifier) { l in
                        Text(Locale.current.localizedString(forIdentifier: l.identifier) ?? l.identifier)
                            .tag(l.identifier)
                    }
                }
                Button("Refresh devices") { model.refreshDevices() }
                Text("Engine, device and language changes apply the next time you press Listen.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Advancing") {
                Picker("Mode", selection: $model.mode) {
                    ForEach(MatchMode.allCases) { m in Text(m.label).tag(m) }
                }
                .pickerStyle(.radioGroup)
                if model.mode == .lead {
                    Stepper("Advance \(model.leadWords) words before end", value: $model.leadWords, in: 1...8)
                } else {
                    Stepper("Words in a row to switch: \(model.confirmWords)", value: $model.confirmWords, in: 1...6)
                    Text("Repeated lines and ad-libs won't move the slide until this many words of the next slide are heard.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Jump to a chorus/verse anywhere in the song", isOn: $model.jumpAnywhere)
                VStack(alignment: .leading) {
                    Text("Match strictness: \(Int(model.threshold * 100))%")
                    Slider(value: $model.threshold, in: 0.4...0.9, step: 0.05)
                    Text("Lower = advances more eagerly; higher = fewer false advances.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Stepper("Look ahead \(model.lookahead) slides", value: $model.lookahead, in: 1...8)
                Toggle("Start the next song in the playlist when it's sung", isOn: $model.autoStartNextSong)
                Text("On the last slide, LyricFollow listens for the first lines of the next song and brings it up.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Learning") {
                Toggle("Learn this team's habits", isOn: $model.learnEnabled)
                Text("Remembers, per song, lines your team repeats, out-of-order jumps, and changes the operator undoes, then waits or jumps accordingly next time.")
                    .font(.caption).foregroundStyle(.secondary)
                if model.presentation != nil {
                    Text(model.learnedFacts == 0 ? "Nothing learned for this song yet." : "\(model.learnedFacts) thing\(model.learnedFacts == 1 ? "" : "s") learned for this song.")
                        .font(.caption)
                }
                HStack {
                    Button("Forget This Song") { model.forgetThisSong() }
                        .disabled(model.presentation == nil)
                    Button("Forget All") { model.forgetAllLearning() }
                }
            }

            Section("About") {
                LabeledContent("Version", value: updater.currentVersionText)
                Button(updater.isWorking ? "Checking…" : "Check for Updates") {
                    Task { await updater.check(silent: false) }
                }
                .disabled(updater.isWorking)
                if !updater.status.isEmpty {
                    Text(updater.status).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct UpdateBanner: View {
    @EnvironmentObject var updater: Updater

    var body: some View {
        if let rel = updater.available {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.white)
                Text("A new version of LyricFollow is ready (build \(rel.build)).")
                    .foregroundStyle(.white)
                    .font(.callout.weight(.semibold))
                if updater.isWorking {
                    Text(updater.status).foregroundStyle(.white.opacity(0.85)).font(.caption)
                }
                Spacer()
                Button("Later") { updater.available = nil }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.white)
                Button("Install & Restart") { Task { await updater.install() } }
                    .disabled(updater.isWorking)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.accentColor)
        }
    }
}
