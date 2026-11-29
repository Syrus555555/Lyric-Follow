import Foundation

enum LyricText {
    /// Lowercase, strip accents/apostrophes/punctuation, split into words.
    static func words(_ s: String) -> [String] {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                               locale: Locale(identifier: "en_US")).lowercased()
        var out = String.UnicodeScalarView()
        for u in folded.unicodeScalars {
            if u == "'" || u == "\u{2019}" { continue }
            if CharacterSet.alphanumerics.contains(u) {
                out.append(u)
            } else {
                out.append(" ")
            }
        }
        return String(out).split(separator: " ").map(String.init)
    }

    /// Fuzzy word equality: exact, shared stem ("sing"/"singing"), or one edit apart for longer words.
    static func similar(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        if a.count >= 4 && b.count >= 4 {
            if a.hasPrefix(b) || b.hasPrefix(a) { return true }
            if levenshteinAtMostOne(a, b) { return true }
        }
        return false
    }

    private static func levenshteinAtMostOne(_ a: String, _ b: String) -> Bool {
        let x = Array(a), y = Array(b)
        if abs(x.count - y.count) > 1 { return false }
        var prev = Array(0...y.count)
        for i in 1...x.count {
            var cur = [i] + Array(repeating: 0, count: y.count)
            for j in 1...y.count {
                cur[j] = Swift.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[y.count] <= 1
    }
}

enum MatchMode: String, CaseIterable, Identifiable {
    case follow
    case lead
    var id: String { rawValue }
    var label: String {
        switch self {
        case .follow: return "Follow: wait to hear the next slide's words (recommended)"
        case .lead: return "Lead: switch on the last words of each slide"
        }
    }
}

struct MatchSettings {
    var mode: MatchMode = .follow
    /// Fraction of recent words that must match a slide (0–1).
    var threshold: Double = 0.6
    /// Lead mode: advance when this many words from the end of the slide are reached.
    var leadWords: Int = 3
    /// How many slides ahead to look for a match.
    var lookahead: Int = 3
    /// Minimum new words heard before any decision.
    var minWords: Int = 3
    /// How many of the most recent words are compared to slides.
    var tailSize: Int = 8
    /// Words in a row from the next slide that must be heard before switching
    /// (stops repeated lines and ad-libs from moving it on).
    var confirmWords: Int = 3
    /// Jump to a chorus/verse elsewhere in the song when it's clearly being sung.
    var jumpAnywhere: Bool = true
}

struct Alignment {
    let matched: Int
    let first: Int   // first matched word position in slide, -1 if none
    let last: Int    // last matched word position in slide, -1 if none
    static let empty = Alignment(matched: 0, first: -1, last: -1)
}

struct MatchDecision {
    var target: Int? = nil
    var reason: String = ""
    var scores: [Int: Double] = [:]
}

struct SlideScore {
    let score: Double      // fraction of (cleaned) recent words that line up with the slide
    let align: Alignment
    let run: Int           // longest run of consecutive words matching the slide in order
    static let zero = SlideScore(score: 0, align: .empty, run: 0)
}

enum LyricMatcher {
    /// Ad-libs and worship-leader prompts. Ignored when matching a slide, unless that slide contains them.
    static let fillers: Set<String> = [
        "yeah", "yea", "yes", "oh", "ooh", "oooh", "ah", "aah", "hey", "whoa", "woah", "uh", "mm", "hmm",
        "come", "on", "cmon", "church", "everybody", "sing", "it", "lets", "go", "again", "one", "more",
        "time", "say", "lift", "your", "voice", "hands", "up", "louder", "praise", "him", "lord", "jesus",
        "god", "hallelujah", "na", "la",
    ]

    static func clean(_ tail: [String], for slide: [String]) -> [String] {
        let sw = Set(slide)
        return tail.filter { !(fillers.contains($0) && !sw.contains($0)) }
    }

    /// Fuzzy longest-common-subsequence alignment of recent words against a slide's words.
    static func align(_ tail: [String], _ slide: [String]) -> Alignment {
        let m = tail.count, n = slide.count
        guard m > 0, n > 0 else { return .empty }
        var eq = Array(repeating: Array(repeating: false, count: n), count: m)
        for i in 0..<m {
            for j in 0..<n {
                eq[i][j] = LyricText.similar(tail[i], slide[j])
            }
        }
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in 1...m {
            for j in 1...n {
                dp[i][j] = eq[i - 1][j - 1] ? dp[i - 1][j - 1] + 1 : max(dp[i - 1][j], dp[i][j - 1])
            }
        }
        var i = m, j = n, first = -1, last = -1
        while i > 0 && j > 0 {
            if eq[i - 1][j - 1] && dp[i][j] == dp[i - 1][j - 1] + 1 {
                if last < 0 { last = j - 1 }
                first = j - 1
                i -= 1
                j -= 1
            } else if dp[i - 1][j] >= dp[i][j - 1] {
                i -= 1
            } else {
                j -= 1
            }
        }
        return Alignment(matched: dp[m][n], first: first, last: last)
    }

    /// Longest run of consecutive tail words that match consecutive slide words.
    static func longestRun(_ tail: [String], _ slide: [String]) -> Int {
        guard !tail.isEmpty, !slide.isEmpty else { return 0 }
        var best = 0
        var prev = Array(repeating: 0, count: slide.count + 1)
        for i in 0..<tail.count {
            var cur = Array(repeating: 0, count: slide.count + 1)
            for j in 0..<slide.count where LyricText.similar(tail[i], slide[j]) {
                cur[j + 1] = prev[j] + 1
                best = max(best, cur[j + 1])
            }
            prev = cur
        }
        return best
    }

    static func measure(tail: [String], slide: [String]) -> SlideScore {
        guard !slide.isEmpty else { return .zero }
        let t = clean(tail, for: slide)
        guard !t.isEmpty else { return .zero }
        let a = align(t, slide)
        return SlideScore(score: Double(a.matched) / Double(min(t.count, slide.count)),
                          align: a, run: longestRun(t, slide))
    }

    /// Fraction of `tail` words that line up with `slide` (0–1).
    static func score(tail: [String], slide: [String]) -> Double {
        measure(tail: tail, slide: slide).score
    }

    /// Decide whether to move off the current slide.
    /// - slides: words per cue (empty array = blank/disabled slide, never matched)
    /// - fresh: words heard since the current slide went live
    static func evaluate(slides: [[String]], current: Int, fresh: [String], settings s: MatchSettings,
                         hints: SongHints = SongHints()) -> MatchDecision {
        var d = MatchDecision()
        guard fresh.count >= s.minWords else {
            d.reason = "listening…"
            return d
        }
        let tail = Array(fresh.suffix(s.tailSize))

        func measureSlide(_ idx: Int) -> SlideScore {
            guard idx >= 0, idx < slides.count else { return .zero }
            return measure(tail: tail, slide: slides[idx])
        }

        let curWords: [String] = (current >= 0 && current < slides.count) ? slides[current] : []
        let cur = measureSlide(current)
        if current >= 0 && current < slides.count { d.scores[current] = cur.score }
        let heardFrac = curWords.isEmpty ? 1.0 : Double(fresh.count) / Double(curWords.count)

        // Score the look-ahead window (for display and decision).
        var candidates: [(Int, SlideScore)] = []
        let lower = max(0, current + 1)
        let upper = min(slides.count, lower + s.lookahead)
        if lower < upper {
            for j in lower..<upper where !slides[j].isEmpty {
                let m = measureSlide(j)
                d.scores[j] = m.score
                candidates.append((j, m))
            }
        }

        // Lead mode: the singer has reached the last few words of the current slide.
        let extra = hints.extraConfirm[current] ?? 0   // learned: this team repeats / lingers here
        if s.mode == .lead, !hints.noLead.contains(current), !curWords.isEmpty, cur.score >= s.threshold, heardFrac >= 0.5,
           cur.align.last >= curWords.count - s.leadWords, current + 1 < slides.count {
            d.target = current + 1
            d.reason = "reached end of slide \(current + 1)"
            return d
        }

        // Follow: the singer has started a later slide — confirmed by several words in a row.
        for (j, m) in candidates {
            let needRun = min(s.confirmWords + extra, slides[j].count)
            guard m.score >= s.threshold, m.run >= needRun else { continue }
            let clearlyBetter = m.score >= cur.score + 0.15
            // Repeated identical slides (e.g. chorus twice): most of the current slide has been
            // heard and we're now hearing the *start* of the next one.
            let looped = heardFrac >= 0.6 && Double(m.align.last) < max(1.0, Double(slides[j].count) * 0.6)
            if clearlyBetter || looped {
                d.target = j
                d.reason = "hearing slide \(j + 1) (\(Int(m.score * 100))% match)"
                return d
            }
        }

        // Jump: they've gone to a chorus/verse somewhere else in the song.
        if s.jumpAnywhere, fresh.count >= s.confirmWords + 1 {
            var found: [(Int, Double)] = []
            for k in slides.indices {
                if k == current || k == current - 1 || slides[k].isEmpty || (k >= lower && k < upper) { continue }
                let m = measureSlide(k)
                if hints.learnedJumps.contains(k) {
                    // The team has gone here from this slide before: same bar as the next slide.
                    let needRun = min(slides[k].count, s.confirmWords + extra)
                    if m.run >= needRun, m.score >= s.threshold + 0.05, m.score >= cur.score + 0.15 {
                        found.append((k, m.score + 0.1))   // prefer learned jumps
                    }
                } else {
                    let needRun = min(slides[k].count, max(s.confirmWords + 1 + extra, 4))
                    if m.run >= needRun, m.score >= max(0.8, s.threshold + 0.2), m.score >= cur.score + 0.3 {
                        found.append((k, m.score))
                    }
                }
            }
            if let top = found.map({ $0.1 }).max() {
                // Same lyrics can appear several times (chorus x3): take the nearest one ahead, else the nearest behind.
                let near = found.filter { $0.1 >= top - 0.05 }.map { $0.0 }
                let target = near.filter { $0 > current }.min() ?? near.max()!
                d.target = target
                d.scores[target] = min(top, 1)
                d.reason = hints.learnedJumps.contains(target)
                    ? "jumped to slide \(target + 1) (learned from earlier)"
                    : "jumped to slide \(target + 1) (\(Int(min(top, 1) * 100))% match)"
                return d
            }
        }

        d.reason = cur.score >= s.threshold ? "on slide \(current + 1)" : "no confident match"
        return d
    }
}
