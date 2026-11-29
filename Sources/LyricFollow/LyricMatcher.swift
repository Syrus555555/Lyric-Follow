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
        case .follow: return "Follow (switch when next slide is sung)"
        case .lead: return "Lead (switch on last words of slide)"
        }
    }
}

struct MatchSettings {
    var mode: MatchMode = .lead
    /// Fraction of recent words that must match a slide (0–1).
    var threshold: Double = 0.6
    /// Lead mode: advance when this many words from the end of the slide are reached.
    var leadWords: Int = 3
    /// How many slides ahead to look for a match.
    var lookahead: Int = 3
    /// Minimum new words heard before any decision.
    var minWords: Int = 3
    /// How many of the most recent words are compared to slides.
    var tailSize: Int = 6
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

enum LyricMatcher {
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

    /// Fraction of `tail` words that line up with `slide` (0–1).
    static func score(tail: [String], slide: [String]) -> Double {
        guard !tail.isEmpty, !slide.isEmpty else { return 0 }
        return Double(align(tail, slide).matched) / Double(min(tail.count, slide.count))
    }

    /// Decide whether to move off the current slide.
    /// - slides: words per cue (empty array = blank/disabled slide, never matched)
    /// - fresh: words heard since the current slide went live
    static func evaluate(slides: [[String]], current: Int, fresh: [String], settings s: MatchSettings) -> MatchDecision {
        var d = MatchDecision()
        guard fresh.count >= s.minWords else {
            d.reason = "listening…"
            return d
        }
        let tail = Array(fresh.suffix(s.tailSize))

        func score(_ idx: Int) -> (Double, Alignment) {
            guard idx >= 0, idx < slides.count, !slides[idx].isEmpty else { return (0, .empty) }
            let w = slides[idx]
            let a = align(tail, w)
            return (Double(a.matched) / Double(min(tail.count, w.count)), a)
        }

        let curWords: [String] = (current >= 0 && current < slides.count) ? slides[current] : []
        let (curScore, curAlign) = score(current)
        if current >= 0 && current < slides.count { d.scores[current] = curScore }
        let heardFrac = curWords.isEmpty ? 1.0 : Double(fresh.count) / Double(curWords.count)

        // Score the look-ahead window (for display and decision).
        var candidates: [(Int, Double, Alignment)] = []
        let lower = max(0, current + 1)
        let upper = min(slides.count, lower + s.lookahead)
        if lower < upper {
            for j in lower..<upper where !slides[j].isEmpty {
                let (sc, al) = score(j)
                d.scores[j] = sc
                candidates.append((j, sc, al))
            }
        }

        // Lead mode: the singer has reached the last few words of the current slide.
        if s.mode == .lead, !curWords.isEmpty, curScore >= s.threshold, heardFrac >= 0.5,
           curAlign.last >= curWords.count - s.leadWords, current + 1 < slides.count {
            d.target = current + 1
            d.reason = "reached end of slide \(current + 1)"
            return d
        }

        // Follow (and fallback for lead): the singer has started a later slide.
        for (j, sc, al) in candidates {
            guard sc >= s.threshold else { continue }
            let clearlyBetter = sc >= curScore + 0.15
            // Handles repeated identical slides (e.g. chorus twice): most of the current slide
            // has been heard and we're now hearing the *start* of the next one.
            let looped = heardFrac >= 0.7 && Double(al.last) < max(1.0, Double(slides[j].count) * 0.6)
            if clearlyBetter || looped {
                d.target = j
                d.reason = "hearing slide \(j + 1) (\(Int(sc * 100))% match)"
                return d
            }
        }
        d.reason = curScore >= s.threshold ? "on slide \(current + 1)" : "no confident match"
        return d
    }
}
