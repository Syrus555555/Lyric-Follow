import SwiftUI
import AppKit

@main
struct LyricFollowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("LyricFollow") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 980, minHeight: 640)
        }
        .commands {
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
                Button("Reload Slides") { Task { await model.loadPresentation() } }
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

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.presentation?.name ?? "No active presentation")
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                Text(model.presentation == nil
                     ? "Click a slide of the song in ProPresenter to make it active."
                     : "Slide \(model.currentIndex + 1) of \(model.presentation?.slides.count ?? 0) · \(model.decisionText)")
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
            }

            Section("AI recognition") {
                Picker("Engine", selection: $model.engine) {
                    ForEach(RecognitionEngine.allCases) { e in Text(e.label).tag(e) }
                }
                if model.engine == .whisper {
                    Picker("Model", selection: $model.whisperModel) {
                        ForEach(WhisperModelChoice.allCases) { m in Text(m.label).tag(m) }
                    }
                    Toggle("Prime Whisper with upcoming lyrics", isOn: $model.primeWithLyrics)
                    Text("Runs OpenAI's Whisper model on this Mac. The model downloads once (internet needed the first time). After that it works offline. Priming improves accuracy but can occasionally make Whisper 'hear' a lyric early.")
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
                }
                VStack(alignment: .leading) {
                    Text("Match strictness: \(Int(model.threshold * 100))%")
                    Slider(value: $model.threshold, in: 0.4...0.9, step: 0.05)
                    Text("Lower = advances more eagerly; higher = fewer false advances.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Stepper("Look ahead \(model.lookahead) slides", value: $model.lookahead, in: 1...8)
            }
        }
        .formStyle(.grouped)
    }
}
