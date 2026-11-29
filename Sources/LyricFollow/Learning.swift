import Foundation

/// What LyricFollow has learned about how this team sings a particular song.
/// Keyed by slide *lyrics* (not position), so it survives arrangement changes.
struct SongMemory: Codable {
    /// Slide lyrics → how many times the team repeated that slide's line(s).
    var repeats: [String: Int] = [:]
    /// Slide lyrics → how many times an automatic advance off this slide was undone by the operator.
    var corrections: [String: Int] = [:]
    /// From-slide lyrics → to-slide lyrics → times the team went there out of order.
    var jumps: [String: [String: Int]] = [:]

    var isEmpty: Bool { repeats.isEmpty && corrections.isEmpty && jumps.isEmpty }
    var factCount: Int { repeats.count + corrections.count + jumps.values.reduce(0) { $0 + $1.count } }
}

/// Hints for the matcher, derived from SongMemory for the current presentation.
struct SongHints {
    /// Slide index → extra consecutive words required before leaving it.
    var extraConfirm: [Int: Int] = [:]
    /// Slides where "Lead" mode should wait to hear the next slide instead.
    var noLead: Set<Int> = []
    /// Slides the team has jumped to from the current slide before (easier to jump to).
    var learnedJumps: Set<Int> = []
}

@MainActor
final class LearningStore {
    private let defaultsKey = "songMemory.v1"
    private var store: [String: SongMemory] = [:]

    init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode([String: SongMemory].self, from: data) {
            store = decoded
        }
    }

    static func songKey(_ p: PPPresentation) -> String { p.uuid.isEmpty ? p.name : p.uuid }
    static func slideKey(_ s: PPSlide) -> String { s.words.joined(separator: " ") }

    func memory(for p: PPPresentation) -> SongMemory { store[Self.songKey(p)] ?? SongMemory() }

    func update(_ p: PPPresentation, _ change: (inout SongMemory) -> Void) {
        var m = memory(for: p)
        change(&m)
        store[Self.songKey(p)] = m
        save()
    }

    func forget(_ p: PPPresentation) {
        store[Self.songKey(p)] = nil
        save()
    }

    func forgetAll() {
        store = [:]
        save()
    }

    func hints(for p: PPPresentation, current: Int) -> SongHints {
        let m = memory(for: p)
        guard !m.isEmpty else { return SongHints() }
        var h = SongHints()
        for s in p.slides where !s.words.isEmpty {
            let k = Self.slideKey(s)
            let extra = min(2, (m.repeats[k].map { $0 >= 1 ? 1 : 0 } ?? 0) + min(2, m.corrections[k] ?? 0))
            if extra > 0 {
                h.extraConfirm[s.id] = extra
                h.noLead.insert(s.id)
            }
        }
        if current >= 0, current < p.slides.count, let targets = m.jumps[Self.slideKey(p.slides[current])] {
            for s in p.slides where !s.words.isEmpty && (targets[Self.slideKey(s)] ?? 0) >= 1 {
                h.learnedJumps.insert(s.id)
            }
        }
        return h
    }

    private func save() {
        // Keep the store bounded.
        if store.count > 300 {
            for key in store.keys.prefix(store.count - 300) { store[key] = nil }
        }
        if let data = try? JSONEncoder().encode(store) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}
